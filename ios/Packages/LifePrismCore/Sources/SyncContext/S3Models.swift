import Foundation
import LifePrismShared

// MARK: - Frozen Protocol & Cryptographic Constants (mirrors contracts/s3-crypto.v2.json)

public enum S3CryptoConstants {
    public static let vaultFormat = "lifeprism-s3-vault-v2"
    public static let rosterFormat = "lifeprism-s3-roster-v2"
    public static let rosterFormatV2 = "lifeprism-s3-roster-v2"
    public static let rosterFormatV3 = "lifeprism-s3-roster-v3"
    public static let snapshotMetaFormat = "lifeprism-s3-snapshot-meta-v2"
    public static let snapshotPartFormat = "lifeprism-s3-snapshot-part-v2"
    public static let syncProtocolVersion: Int64 = SyncProtocolConstants.protocolVersion // 3
    public static let syncSchemaVersion: Int64 = 2

    public static let snapshotMetaMaxEnvelopeBytes: Int64 = 4 * 1024 * 1024
    public static let snapshotPartSoftBudgetBytes: Int = 8 * 1024 * 1024
    public static let snapshotPartMaxPlainBytes: Int64 = 16 * 1024 * 1024 + 64 * 1024
    public static let snapshotPartMaxEnvelopeBytes: Int64 = 20 * 1024 * 1024
    public static let snapshotMaxParts: Int64 = 512
    public static let snapshotMaxTotalPlainBytes: Int64 = 512 * 1024 * 1024

    public static let recoveryKeyAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    public static let recoveryKeyPrefix = "LP2-"
    public static let recoveryKeyBytes = 16
    public static let recoveryKeyNetChars = 28
    public static let recoveryKeyCheckDomain = Data("LP2-RK-CHK|".utf8)
    public static let maxPassphraseUtf8Bytes = 1024

    public static let argon2idAlg = "argon2id"
    public static let argon2idVersion: Int64 = 19 // 0x13
    public static let argon2idDefaultMKib: Int64 = 65536
    public static let argon2idDefaultT: Int64 = 3
    public static let argon2idDefaultP: Int64 = 1
    public static let argon2idMinMKib: Int64 = 16384
    public static let argon2idMaxMKib: Int64 = 262144
    public static let argon2idMinT: Int64 = 1
    public static let argon2idMaxT: Int64 = 10
    public static let argon2idMinP: Int64 = 1
    public static let argon2idMaxP: Int64 = 4
    public static let argon2idDkLen: Int64 = 32
    public static let argon2idSaltLen = 32

    public static let wrapNonceLen = 12
    public static let wrapCiphertextLen = 32
    public static let wrapTagLen = 16
    public static let wrapAadRdkPrefix = Data("LP2-WRAP|rdk|".utf8)
    public static let wrapAadAdminPrefix = Data("LP2-WRAP|admin|".utf8)

    public static let hkdfInfoObjAead = Data("lp-v2:obj-aead".utf8)
    public static let hkdfInfoBlobAead = Data("lp-v2:blob-aead".utf8)
    public static let hkdfInfoBlobPathMac = Data("lp-v2:blob-path-mac".utf8)

    public static let lpe2Magic = Data("LPE2".utf8)
    public static let lpe2HeaderLen = 50
    public static let lpe2TagLen = 16
    public static let lpe2SigLen = 64
    public static let lpe2MinEnvelopeLen = 130
    public static let lpe2MaxEnvelopeLen = 20 * 1024 * 1024
    public static let lpe2MaxPlaintextLen = 16 * 1024 * 1024 + 64 * 1024
    public static let lpe2FlagNone: UInt8 = 0x00
    public static let lpe2FlagZlib: UInt8 = 0x01
    public static let lpe2SignerAdmin: UInt8 = 0x01
    public static let lpe2SignerDevice: UInt8 = 0x02
    public static let lpe2AdminSlotHex = String(repeating: "0", count: 32)
    public static let lpe2AadPrefix = Data("LPE2-AAD|".utf8)
    public static let lpe2SigPrefix = Data("LPE2-SIG|".utf8)

    public static let lpb2Magic = Data("LPB2".utf8)
    public static let lpb2HeaderLen = 48
    public static let lpb2PlainChunkSize: UInt32 = 4 * 1024 * 1024
    public static let lpb2TagLen = 16
    public static let lpb2MaxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes
    public static let lpb2MaxChunks: Int64 = (Int64(1) << 31) - 1
    public static let lpb2ReservedBytes = Data(repeating: 0, count: 8)
    public static let lpb2AadPrefix = Data("LPB2-AAD|".utf8)

    public static let certVersion: Int64 = 1
    public static let retireTicketVersion: Int64 = 1
    public static let certSigPrefix = Data("LP2-CERT|".utf8)
    public static let handoverSigPrefix = Data("LP2-HANDOVER|".utf8)
    public static let retireTicketSigPrefix = Data("LP2-RETIRE-TICKET|".utf8)

    public static let deviceRosterRelKey = "device_roster.lpe"
    public static let maxControlBodyBytes = 4 * 1024 * 1024
    public static let maxRelKeyUtf8Bytes = 65535
}

// MARK: - Strict Hex, Base64, RelKey & Duplicate-Key-Rejecting Control JSON Helpers

public func requireHex32(_ value: String, field: String, allowAllZero: Bool = false) throws -> String {
    let bytes = Array(value.utf8)
    guard bytes.count == 32 else {
        throw SyncCoreError.validation(code: "INVALID_HEX_ID", detail: "\(field) must be 32 lowercase hex chars")
    }
    var allZero = true
    for b in bytes {
        let isDigit = b >= 48 && b <= 57
        let isLowerHex = b >= 97 && b <= 102
        guard isDigit || isLowerHex else {
            throw SyncCoreError.validation(code: "INVALID_HEX_ID", detail: "\(field) contains invalid hex char")
        }
        if b != 48 { allZero = false }
    }
    if !allowAllZero && allZero {
        throw SyncCoreError.validation(code: "INVALID_HEX_ID", detail: "\(field) must not be all-zero")
    }
    return value
}

public func hexToBytes(_ hex: String) throws -> Data {
    let bytes = Array(hex.utf8)
    guard bytes.count % 2 == 0 else {
        throw SyncCoreError.validation(code: "INVALID_HEX", detail: "Odd hex length")
    }
    var out = Data()
    out.reserveCapacity(bytes.count / 2)
    func nibble(_ b: UInt8) throws -> UInt8 {
        if b >= 48 && b <= 57 { return b - 48 }
        if b >= 97 && b <= 102 { return b - 87 }
        if b >= 65 && b <= 70 { return b - 55 }
        throw SyncCoreError.validation(code: "INVALID_HEX", detail: "Invalid hex byte \(b)")
    }
    var i = 0
    while i < bytes.count {
        let hi = try nibble(bytes[i])
        let lo = try nibble(bytes[i + 1])
        out.append((hi << 4) | lo)
        i += 2
    }
    return out
}

public func bytesToLowerHex(_ data: Data) -> String {
    let table: [UInt8] = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(data.count * 2)
    for byte in data {
        out.append(table[Int(byte >> 4)])
        out.append(table[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

public func decodeStrictBase64(_ value: String, field: String, expectedLen: Int? = nil) throws -> Data {
    guard !value.isEmpty, value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
        throw SyncCoreError.validation(code: "INVALID_BASE64", detail: "\(field) must be non-empty canonical base64")
    }
    guard let decoded = Data(base64Encoded: value) else {
        throw SyncCoreError.validation(code: "INVALID_BASE64", detail: "\(field) is not valid RFC 4648 base64")
    }
    guard decoded.base64EncodedString() == value else {
        throw SyncCoreError.validation(code: "INVALID_BASE64", detail: "\(field) is not canonical RFC 4648 base64")
    }
    if let expectedLen, decoded.count != expectedLen {
        throw SyncCoreError.validation(
            code: "INVALID_BASE64_LENGTH",
            detail: "\(field) decoded to \(decoded.count) bytes, expected \(expectedLen)"
        )
    }
    return decoded
}

public func validateS3RelKey(_ relKey: String) throws -> Data {
    guard !relKey.isEmpty,
          !relKey.hasPrefix("/"),
          !relKey.hasSuffix("/"),
          !relKey.contains("//"),
          !relKey.split(separator: "/").contains("..")
    else {
        throw SyncCoreError.validation(code: "INVALID_REL_KEY", detail: "Invalid S3 rel_key '\(relKey)'")
    }
    let data = Data(relKey.utf8)
    guard data.count <= S3CryptoConstants.maxRelKeyUtf8Bytes else {
        throw SyncCoreError.validation(code: "INVALID_REL_KEY", detail: "rel_key exceeds 65535 UTF-8 bytes")
    }
    return data
}

public func rosterArchiveRelKey(generation: Int64) throws -> String {
    guard generation >= 1 else {
        throw SyncCoreError.validation(code: "INVALID_ROSTER", detail: "generation must be >= 1")
    }
    let raw = String(generation)
    let padded = String(repeating: "0", count: max(0, 20 - raw.count)) + raw
    return "rosters/gen-\(padded).lpe"
}

public func snapshotLatestRelKey(term: Int64) throws -> String {
    guard term >= 1 else {
        throw SyncCoreError.validation(code: "INVALID_SNAPSHOT_TERM", detail: "term must be >= 1")
    }
    return "snapshots/terms/\(term)/latest.lpe"
}

public func snapshotMetaRelKey(term: Int64, snapshotId: String) throws -> String {
    guard term >= 1 else {
        throw SyncCoreError.validation(code: "INVALID_SNAPSHOT_TERM", detail: "term must be >= 1")
    }
    let sid = try requireIdentifier(snapshotId, label: "snapshot_id")
    return "snapshots/terms/\(term)/\(sid)/meta.lpe"
}

public func snapshotPartRelKey(term: Int64, snapshotId: String, index: Int64) throws -> String {
    guard term >= 1, index >= 0 else {
        throw SyncCoreError.validation(code: "INVALID_SNAPSHOT_PART", detail: "Invalid term or part index")
    }
    let sid = try requireIdentifier(snapshotId, label: "snapshot_id")
    let raw = String(index)
    let padded = String(repeating: "0", count: max(0, 6 - raw.count)) + raw
    return "snapshots/terms/\(term)/\(sid)/parts/\(padded).lpe"
}

/// Distinct keystore unavailability error (NEVER treated as absent `nil`!).
public struct S3KeyStoreUnavailableError: Error, Sendable, Equatable {
    public let code: String
    public let detail: String
    public init(detail: String, code: String = "S3_KEYSTORE_UNAVAILABLE") {
        self.code = code
        self.detail = detail
    }
}

/// Raised when a local cursor cannot prove ancestry to an authorized snapshot baseline across missing/corrupt segments.
public struct SnapshotBaselineRebaseRequiredError: Error, Sendable, Equatable {
    public let snapshotRef: SnapshotAuthorizedRef
    public let slotId: String
    public let unprovableLocalAnchor: Bool
    public let detail: String
    public init(
        snapshotRef: SnapshotAuthorizedRef,
        slotId: String,
        unprovableLocalAnchor: Bool,
        detail: String
    ) {
        self.snapshotRef = snapshotRef
        self.slotId = slotId
        self.unprovableLocalAnchor = unprovableLocalAnchor
        self.detail = detail
    }
}

public func computeRegisteredTablesHashInput(_ tables: [String]) throws -> Data {
    var unique: [String] = []
    var seen: Set<String> = []
    for t in tables {
        let checked = try requireIdentifier(t, label: "registered_table")
        if seen.insert(checked).inserted {
            unique.append(checked)
        }
    }
    guard !unique.isEmpty else {
        throw SyncCoreError.validation(code: "INVALID_TABLES", detail: "registered_tables must be non-empty")
    }
    unique.sort { utf8LessThan($0, $1) }
    return Data(CanonicalJSON.encodeStringArray(unique).utf8)
}

// MARK: - Strict RFC 8259 Control JSON Parser (rejects duplicate keys, non-ASCII keys, bool/float confusion)

public enum StrictJSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([StrictJSONValue])
    case object([String: StrictJSONValue])

    public func toJSONValue() -> JSONValue {
        switch self {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d)
        case .string(let s): return .string(s)
        case .array(let arr): return .array(arr.map { $0.toJSONValue() })
        case .object(let dict):
            let pairs = dict.map { (key: $0.key, value: $0.value.toJSONValue()) }
            return .object(pairs)
        }
    }
}

public func parseStrictControlJSON(_ data: Data) throws -> [String: StrictJSONValue] {
    var parser = StrictControlJSONParser(bytes: Array(data))
    let root = try parser.parseRoot()
    guard case .object(let dict) = root else {
        throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Control JSON root must be an object")
    }
    return dict
}

private struct StrictControlJSONParser {
    let bytes: [UInt8]
    var idx: Int = 0
    var depth: Int = 0
    static let maxDepth = 64

    mutating func parseRoot() throws -> StrictJSONValue {
        skipWhitespace()
        let val = try parseValue()
        skipWhitespace()
        guard idx == bytes.count else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Trailing bytes after JSON document")
        }
        return val
    }

    private mutating func skipWhitespace() {
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                idx += 1
            } else {
                break
            }
        }
    }

    private mutating func parseValue() throws -> StrictJSONValue {
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "JSON nesting too deep")
        }
        skipWhitespace()
        guard idx < bytes.count else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unexpected EOF in JSON")
        }
        switch bytes[idx] {
        case 0x7B: return try parseObject() // '{'
        case 0x5B: return try parseArray()  // '['
        case 0x22: return .string(try parseString()) // '"'
        case 0x74: // 't'
            try expectLiteral("true")
            return .bool(true)
        case 0x66: // 'f'
            try expectLiteral("false")
            return .bool(false)
        case 0x6E: // 'n'
            try expectLiteral("null")
            return .null
        case 0x2D, 0x30...0x39:
            return try parseNumber()
        default:
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unexpected JSON token")
        }
    }

    private mutating func expectLiteral(_ lit: String) throws {
        let target = Array(lit.utf8)
        guard idx + target.count <= bytes.count else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Truncated literal \(lit)")
        }
        for i in 0..<target.count {
            guard bytes[idx + i] == target[i] else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Malformed literal \(lit)")
            }
        }
        idx += target.count
    }

    private mutating func parseObject() throws -> StrictJSONValue {
        idx += 1 // '{'
        skipWhitespace()
        var dict: [String: StrictJSONValue] = [:]
        if idx < bytes.count && bytes[idx] == 0x7D { // '}'
            idx += 1
            return .object(dict)
        }
        while true {
            skipWhitespace()
            guard idx < bytes.count && bytes[idx] == 0x22 else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Expected string key in JSON object")
            }
            let key = try parseString()
            guard key.utf8.allSatisfy({ $0 < 128 }) else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Control JSON key must be ASCII")
            }
            guard dict[key] == nil else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Duplicate key '\(key)' in control JSON")
            }
            skipWhitespace()
            guard idx < bytes.count && bytes[idx] == 0x3A else { // ':'
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Expected ':' after JSON key")
            }
            idx += 1
            dict[key] = try parseValue()
            skipWhitespace()
            guard idx < bytes.count else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unterminated JSON object")
            }
            if bytes[idx] == 0x7D { // '}'
                idx += 1
                return .object(dict)
            }
            guard bytes[idx] == 0x2C else { // ','
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Expected ',' or '}' in JSON object")
            }
            idx += 1
        }
    }

    private mutating func parseArray() throws -> StrictJSONValue {
        idx += 1 // '['
        skipWhitespace()
        var items: [StrictJSONValue] = []
        if idx < bytes.count && bytes[idx] == 0x5D { // ']'
            idx += 1
            return .array(items)
        }
        while true {
            items.append(try parseValue())
            skipWhitespace()
            guard idx < bytes.count else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unterminated JSON array")
            }
            if bytes[idx] == 0x5D { // ']'
                idx += 1
                return .array(items)
            }
            guard bytes[idx] == 0x2C else { // ','
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Expected ',' or ']' in JSON array")
            }
            idx += 1
        }
    }

    private mutating func parseString() throws -> String {
        idx += 1 // opening '"'
        var out: [UInt8] = []
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 0x22 { // closing '"'
                idx += 1
                guard let s = String(bytes: out, encoding: .utf8) else {
                    throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid UTF-8 in JSON string")
                }
                return s
            }
            if b < 0x20 {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unescaped control char in JSON string")
            }
            if b == 0x5C { // '\\'
                idx += 1
                guard idx < bytes.count else {
                    throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Truncated escape in JSON string")
                }
                let esc = bytes[idx]
                idx += 1
                switch esc {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x2F: out.append(0x2F)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x75: // \uXXXX
                    let codeUnit = try parseHex4()
                    let scalar: UnicodeScalar
                    if (0xD800...0xDBFF).contains(codeUnit) {
                        guard idx + 6 <= bytes.count, bytes[idx] == 0x5C, bytes[idx + 1] == 0x75 else {
                            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unpaired high surrogate")
                        }
                        idx += 2
                        let low = try parseHex4()
                        guard (0xDC00...0xDFFF).contains(low) else {
                            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid low surrogate")
                        }
                        let combined = 0x10000 + ((UInt32(codeUnit - 0xD800) << 10) | UInt32(low - 0xDC00))
                        guard let sc = UnicodeScalar(combined) else {
                            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid surrogate scalar")
                        }
                        scalar = sc
                    } else if let sc = UnicodeScalar(codeUnit) {
                        scalar = sc
                    } else {
                        throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid unicode escape")
                    }
                    out.append(contentsOf: String(scalar).utf8)
                default:
                    throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid escape sequence")
                }
            } else {
                out.append(b)
                idx += 1
            }
        }
        throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Unterminated JSON string")
    }

    private mutating func parseHex4() throws -> UInt16 {
        guard idx + 4 <= bytes.count else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Truncated \\uXXXX escape")
        }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let b = bytes[idx]
            idx += 1
            let nib: UInt16
            if b >= 48 && b <= 57 { nib = UInt16(b - 48) }
            else if b >= 65 && b <= 70 { nib = UInt16(b - 55) }
            else if b >= 97 && b <= 102 { nib = UInt16(b - 87) }
            else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid hex in \\uXXXX")
            }
            value = (value << 4) | nib
        }
        return value
    }

    private mutating func parseNumber() throws -> StrictJSONValue {
        let start = idx
        var isFloat = false
        if bytes[idx] == 0x2D { idx += 1 }
        guard idx < bytes.count else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Malformed JSON number")
        }
        if bytes[idx] == 0x30 {
            idx += 1
        } else if bytes[idx] >= 0x31 && bytes[idx] <= 0x39 {
            while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { idx += 1 }
        } else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Malformed JSON number")
        }
        if idx < bytes.count && bytes[idx] == 0x2E { // '.'
            isFloat = true
            idx += 1
            guard idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Malformed JSON fraction")
            }
            while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { idx += 1 }
        }
        if idx < bytes.count && (bytes[idx] == 0x65 || bytes[idx] == 0x45) { // 'e'/'E'
            isFloat = true
            idx += 1
            if idx < bytes.count && (bytes[idx] == 0x2B || bytes[idx] == 0x2D) { idx += 1 }
            guard idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Malformed JSON exponent")
            }
            while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { idx += 1 }
        }
        let raw = String(decoding: bytes[start..<idx], as: UTF8.self)
        if !isFloat {
            guard let i = Int64(raw) else {
                throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Integer out of Int64 range: \(raw)")
            }
            return .int(i)
        }
        guard let d = Double(raw), d.isFinite else {
            throw SyncCoreError.validation(code: "INVALID_CONTROL_JSON", detail: "Invalid JSON float: \(raw)")
        }
        return .double(d)
    }
}

private func requireObjectFields(_ obj: [String: StrictJSONValue], expected: Set<String>, code: String) throws {
    guard Set(obj.keys) == expected else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Unexpected fields in control JSON object")
    }
}

private func requireJSONString(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> String {
    guard case .string(let s) = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be a string")
    }
    return s
}

private func requireJSONOptionalString(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> String? {
    guard let val = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Missing field '\(key)'")
    }
    switch val {
    case .null: return nil
    case .string(let s): return s
    default:
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be string or null")
    }
}

private func requireJSONInt(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> Int64 {
    guard case .int(let i) = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be an exact integer")
    }
    return i
}

private func requireJSONObject(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> [String: StrictJSONValue] {
    guard case .object(let sub) = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be an object")
    }
    return sub
}

private func requireJSONOptionalObject(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> [String: StrictJSONValue]? {
    guard let val = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Missing field '\(key)'")
    }
    switch val {
    case .null: return nil
    case .object(let sub): return sub
    default:
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be object or null")
    }
}

// MARK: - S3 Configuration & Redacted Credentials

public enum S3AddressingStyle: String, Sendable, Codable, Equatable {
    case path
    case virtual
}

public enum S3TlsMode: String, Sendable, Codable, Equatable {
    case system
    case customCa = "custom_ca"
    case pinnedSha256 = "pinned_sha256"
}

public struct S3Config: Sendable, Equatable {
    public let endpoint: String
    public let region: String
    public let bucket: String
    public let prefix: String
    public let addressingStyle: S3AddressingStyle
    public let tlsMode: S3TlsMode
    public let caCertPem: String?
    public let pinnedCertFingerprint: String?
    public let configRevision: Int64
    public let allowInsecureLoopbackHTTP: Bool

    public let scheme: String
    public let host: String
    public let port: Int

    public init(
        endpoint: String,
        region: String,
        bucket: String,
        prefix: String = "",
        addressingStyle: S3AddressingStyle = .path,
        tlsMode: S3TlsMode = .system,
        caCertPem: String? = nil,
        pinnedCertFingerprint: String? = nil,
        configRevision: Int64 = 1,
        allowInsecureLoopbackHTTP: Bool = false
    ) throws {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let rawScheme = comps.scheme?.lowercased(),
              (rawScheme == "https" || rawScheme == "http"),
              let rawHost = comps.host?.lowercased(), !rawHost.isEmpty,
              comps.user == nil, comps.password == nil,
              comps.query == nil, comps.fragment == nil,
              (comps.path.isEmpty || comps.path == "/")
        else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "S3 endpoint must be a valid origin URL")
        }
        let resolvedPort = comps.port ?? (rawScheme == "https" ? 443 : 80)
        guard (1...65535).contains(resolvedPort) else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "S3 endpoint port out of range")
        }
        let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]
        if rawScheme != "https" {
            guard allowInsecureLoopbackHTTP && loopbackHosts.contains(rawHost) else {
                throw SyncCoreError.validation(
                    code: "S3_TLS_REQUIRED",
                    detail: "S3 endpoint MUST use https:// (plaintext http:// is forbidden in production)"
                )
            }
        }
        guard !region.isEmpty, region.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }) else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "Invalid S3 region '\(region)'")
        }
        guard bucket.count >= 3 && bucket.count <= 63,
              bucket.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 })
        else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "Invalid S3 bucket '\(bucket)'")
        }
        guard !prefix.hasPrefix("/"), !prefix.hasSuffix("/"), !prefix.contains("//"),
              prefix.utf8.allSatisfy({ $0 >= 32 && $0 != 127 })
        else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "Invalid S3 prefix")
        }
        if tlsMode == .customCa {
            guard let ca = caCertPem, ca.contains("BEGIN CERTIFICATE") else {
                throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "custom_ca requires valid PEM certificate")
            }
        }
        if tlsMode == .pinnedSha256 {
            guard let pin = pinnedCertFingerprint else {
                throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "pinned_sha256 requires pinnedCertFingerprint")
            }
            _ = try validateSha256(pin, code: "INVALID_S3_CONFIG")
            if let ca = caCertPem {
                guard ca.contains("BEGIN CERTIFICATE") else {
                    throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "caCertPem must be valid PEM")
                }
            }
        }
        guard configRevision >= 1 else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "configRevision must be >= 1")
        }

        self.endpoint = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        self.region = region
        self.bucket = bucket
        self.prefix = prefix
        self.addressingStyle = addressingStyle
        self.tlsMode = tlsMode
        self.caCertPem = caCertPem
        self.pinnedCertFingerprint = pinnedCertFingerprint
        self.configRevision = configRevision
        self.allowInsecureLoopbackHTTP = allowInsecureLoopbackHTTP
        self.scheme = rawScheme
        self.host = rawHost
        self.port = resolvedPort
    }

    public var expectedRequestHost: String {
        addressingStyle == .virtual ? "\(bucket).\(host)" : host
    }

    public var isDefaultPort: Bool {
        (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
    }

    public var hostHeaderValue: String {
        let formattedHost = expectedRequestHost.contains(":") ? "[\(expectedRequestHost)]" : expectedRequestHost
        return isDefaultPort ? formattedHost : "\(formattedHost):\(port)"
    }

    public func fullKey(_ relKey: String) throws -> String {
        _ = try validateS3RelKey(relKey)
        return prefix.isEmpty ? relKey : "\(prefix)/\(relKey)"
    }
}

public struct S3Credentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accessKeyId: String
    public let secretAccessKey: String

    public init(accessKeyId: String, secretAccessKey: String) throws {
        guard !accessKeyId.isEmpty, accessKeyId.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw SyncCoreError.validation(code: "INVALID_S3_CREDENTIALS", detail: "Invalid accessKeyId")
        }
        guard !secretAccessKey.isEmpty, secretAccessKey.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw SyncCoreError.validation(code: "INVALID_S3_CREDENTIALS", detail: "Invalid secretAccessKey")
        }
        self.accessKeyId = accessKeyId
        self.secretAccessKey = secretAccessKey
    }

    public var description: String {
        "S3Credentials(accessKeyId: ***REDACTED***, secretAccessKey: ***REDACTED***)"
    }

    public var debugDescription: String { description }
}

// MARK: - Vault Header, KDF & Key Wrapping Models

public struct KdfParams: Sendable, Equatable {
    public let alg: String
    public let version: Int64
    public let mKib: Int64
    public let t: Int64
    public let p: Int64
    public let dkLen: Int64
    public let saltB64: String
    public let saltBytes: Data

    public init(
        alg: String = S3CryptoConstants.argon2idAlg,
        version: Int64 = S3CryptoConstants.argon2idVersion,
        mKib: Int64,
        t: Int64,
        p: Int64,
        dkLen: Int64 = S3CryptoConstants.argon2idDkLen,
        saltB64: String
    ) throws {
        guard alg == S3CryptoConstants.argon2idAlg else {
            throw SyncCoreError.dataIntegrity(code: "UNSUPPORTED_KDF", detail: "Unsupported KDF alg '\(alg)'")
        }
        guard version == S3CryptoConstants.argon2idVersion else {
            throw SyncCoreError.dataIntegrity(code: "UNSUPPORTED_KDF", detail: "Unsupported Argon2id version \(version)")
        }
        guard (S3CryptoConstants.argon2idMinMKib...S3CryptoConstants.argon2idMaxMKib).contains(mKib) else {
            throw SyncCoreError.dataIntegrity(code: "KDF_PARAMS_OUT_OF_RANGE", detail: "m_kib \(mKib) outside whitelist")
        }
        guard (S3CryptoConstants.argon2idMinT...S3CryptoConstants.argon2idMaxT).contains(t) else {
            throw SyncCoreError.dataIntegrity(code: "KDF_PARAMS_OUT_OF_RANGE", detail: "t \(t) outside whitelist")
        }
        guard (S3CryptoConstants.argon2idMinP...S3CryptoConstants.argon2idMaxP).contains(p) else {
            throw SyncCoreError.dataIntegrity(code: "KDF_PARAMS_OUT_OF_RANGE", detail: "p \(p) outside whitelist")
        }
        guard dkLen == S3CryptoConstants.argon2idDkLen else {
            throw SyncCoreError.dataIntegrity(code: "KDF_PARAMS_OUT_OF_RANGE", detail: "dk_len must be 32")
        }
        let salt = try decodeStrictBase64(saltB64, field: "kdf.salt_b64", expectedLen: S3CryptoConstants.argon2idSaltLen)
        self.alg = alg
        self.version = version
        self.mKib = mKib
        self.t = t
        self.p = p
        self.dkLen = dkLen
        self.saltB64 = saltB64
        self.saltBytes = salt
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "alg", value: .string(alg)),
            (key: "dk_len", value: .int(dkLen)),
            (key: "m_kib", value: .int(mKib)),
            (key: "p", value: .int(p)),
            (key: "salt_b64", value: .string(saltB64)),
            (key: "t", value: .int(t)),
            (key: "version", value: .int(version)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> KdfParams {
        try requireObjectFields(obj, expected: ["alg", "dk_len", "m_kib", "p", "salt_b64", "t", "version"], code: "INVALID_VAULT_HEADER")
        return try KdfParams(
            alg: try requireJSONString(obj, "alg", code: "INVALID_VAULT_HEADER"),
            version: try requireJSONInt(obj, "version", code: "INVALID_VAULT_HEADER"),
            mKib: try requireJSONInt(obj, "m_kib", code: "INVALID_VAULT_HEADER"),
            t: try requireJSONInt(obj, "t", code: "INVALID_VAULT_HEADER"),
            p: try requireJSONInt(obj, "p", code: "INVALID_VAULT_HEADER"),
            dkLen: try requireJSONInt(obj, "dk_len", code: "INVALID_VAULT_HEADER"),
            saltB64: try requireJSONString(obj, "salt_b64", code: "INVALID_VAULT_HEADER")
        )
    }
}

public struct WrappedKey: Sendable, Equatable {
    public let nonceB64: String
    public let ciphertextB64: String
    public let tagB64: String
    public let nonceBytes: Data
    public let ciphertextBytes: Data
    public let tagBytes: Data

    public init(nonceB64: String, ciphertextB64: String, tagB64: String) throws {
        self.nonceBytes = try decodeStrictBase64(nonceB64, field: "wrapped.nonce_b64", expectedLen: S3CryptoConstants.wrapNonceLen)
        self.ciphertextBytes = try decodeStrictBase64(ciphertextB64, field: "wrapped.ciphertext_b64", expectedLen: S3CryptoConstants.wrapCiphertextLen)
        self.tagBytes = try decodeStrictBase64(tagB64, field: "wrapped.tag_b64", expectedLen: S3CryptoConstants.wrapTagLen)
        self.nonceB64 = nonceB64
        self.ciphertextB64 = ciphertextB64
        self.tagB64 = tagB64
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "ciphertext_b64", value: .string(ciphertextB64)),
            (key: "nonce_b64", value: .string(nonceB64)),
            (key: "tag_b64", value: .string(tagB64)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> WrappedKey {
        try requireObjectFields(obj, expected: ["nonce_b64", "ciphertext_b64", "tag_b64"], code: "INVALID_VAULT_HEADER")
        return try WrappedKey(
            nonceB64: try requireJSONString(obj, "nonce_b64", code: "INVALID_VAULT_HEADER"),
            ciphertextB64: try requireJSONString(obj, "ciphertext_b64", code: "INVALID_VAULT_HEADER"),
            tagB64: try requireJSONString(obj, "tag_b64", code: "INVALID_VAULT_HEADER")
        )
    }
}

public struct VaultHeader: Sendable, Equatable {
    public let format: String
    public let vaultId: String
    public let vaultIdBytes: Data
    public let protocolVersion: Int64
    public let schemaVersion: Int64
    public let registeredTablesHash: String
    public let vaultAdminPubkeyB64: String
    public let vaultAdminPubkeyBytes: Data
    public let kdf: KdfParams
    public let wrappedRdk: WrappedKey
    public let wrappedAdminKey: WrappedKey

    public init(
        format: String,
        vaultId: String,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        vaultAdminPubkeyB64: String,
        kdf: KdfParams,
        wrappedRdk: WrappedKey,
        wrappedAdminKey: WrappedKey
    ) throws {
        guard format == S3CryptoConstants.vaultFormat else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_VAULT_HEADER", detail: "Unsupported vault format '\(format)'")
        }
        let vid = try requireHex32(vaultId, field: "vault_id")
        guard protocolVersion >= 1 && schemaVersion >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_VAULT_HEADER", detail: "Vault versions must be >= 1")
        }
        let rth = try validateSha256(registeredTablesHash, code: "INVALID_VAULT_HEADER")
        let pubBytes = try decodeStrictBase64(vaultAdminPubkeyB64, field: "vault_admin_pubkey_b64", expectedLen: 32)
        guard wrappedRdk.nonceBytes != wrappedAdminKey.nonceBytes else {
            throw SyncCoreError.dataIntegrity(
                code: "CRYPTO_NONCE_REUSE_DETECTED",
                detail: "wrapped_rdk and wrapped_admin_key MUST NOT share the same AES-GCM nonce under KEK"
            )
        }
        self.format = format
        self.vaultId = vid
        self.vaultIdBytes = try hexToBytes(vid)
        self.protocolVersion = protocolVersion
        self.schemaVersion = schemaVersion
        self.registeredTablesHash = rth
        self.vaultAdminPubkeyB64 = vaultAdminPubkeyB64
        self.vaultAdminPubkeyBytes = pubBytes
        self.kdf = kdf
        self.wrappedRdk = wrappedRdk
        self.wrappedAdminKey = wrappedAdminKey
    }

    public func immutableHeaderJcsBytes() throws -> Data {
        let obj: JSONValue = .object([
            (key: "format", value: .string(format)),
            (key: "kdf", value: kdf.toJSONValue()),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "vault_admin_pubkey_b64", value: .string(vaultAdminPubkeyB64)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public func toCanonicalBytes() throws -> Data {
        let obj: JSONValue = .object([
            (key: "format", value: .string(format)),
            (key: "kdf", value: kdf.toJSONValue()),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "vault_admin_pubkey_b64", value: .string(vaultAdminPubkeyB64)),
            (key: "vault_id", value: .string(vaultId)),
            (key: "wrapped_admin_key", value: wrappedAdminKey.toJSONValue()),
            (key: "wrapped_rdk", value: wrappedRdk.toJSONValue()),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> VaultHeader {
        let obj = try parseStrictControlJSON(data)
        try requireObjectFields(
            obj,
            expected: [
                "format", "vault_id", "protocol_version", "schema_version",
                "registered_tables_hash", "vault_admin_pubkey_b64", "kdf",
                "wrapped_rdk", "wrapped_admin_key",
            ],
            code: "INVALID_VAULT_HEADER"
        )
        return try VaultHeader(
            format: try requireJSONString(obj, "format", code: "INVALID_VAULT_HEADER"),
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_VAULT_HEADER"),
            protocolVersion: try requireJSONInt(obj, "protocol_version", code: "INVALID_VAULT_HEADER"),
            schemaVersion: try requireJSONInt(obj, "schema_version", code: "INVALID_VAULT_HEADER"),
            registeredTablesHash: try requireJSONString(obj, "registered_tables_hash", code: "INVALID_VAULT_HEADER"),
            vaultAdminPubkeyB64: try requireJSONString(obj, "vault_admin_pubkey_b64", code: "INVALID_VAULT_HEADER"),
            kdf: try KdfParams.fromStrictObject(try requireJSONObject(obj, "kdf", code: "INVALID_VAULT_HEADER")),
            wrappedRdk: try WrappedKey.fromStrictObject(try requireJSONObject(obj, "wrapped_rdk", code: "INVALID_VAULT_HEADER")),
            wrappedAdminKey: try WrappedKey.fromStrictObject(try requireJSONObject(obj, "wrapped_admin_key", code: "INVALID_VAULT_HEADER"))
        )
    }
}

public struct UnwrappedVaultSecrets: Sendable, Equatable, CustomStringConvertible {
    public let vaultId: String
    public let rdk: Data
    public private(set) var vaultAdminSeed: Data

    public mutating func wipeAdminSeed() { vaultAdminSeed.resetBytes(in: 0..<vaultAdminSeed.count) }
    public let vaultAdminPubkey: Data

    public init(vaultId: String, rdk: Data, vaultAdminSeed: Data, vaultAdminPubkey: Data) throws {
        self.vaultId = try requireHex32(vaultId, field: "vault_id")
        guard rdk.count == 32, vaultAdminSeed.count == 32, vaultAdminPubkey.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "Vault secrets must be 32 bytes each")
        }
        self.rdk = rdk
        self.vaultAdminSeed = vaultAdminSeed
        self.vaultAdminPubkey = vaultAdminPubkey
    }

    public var description: String {
        "UnwrappedVaultSecrets(vaultId: \(vaultId), rdk: ***REDACTED***)"
    }
}

// MARK: - Envelope & LPB2 Models

public struct LPE2Header: Sendable, Equatable {
    public let flags: UInt8
    public let signerKind: UInt8
    public let signerSlotIdHex: String
    public let objSalt: Data
    public let nonce: Data
    public let rawHeader: Data

    public var isCompressed: Bool { (flags & S3CryptoConstants.lpe2FlagZlib) != 0 }

    public init(
        flags: UInt8,
        signerKind: UInt8,
        signerSlotIdHex: String,
        objSalt: Data,
        nonce: Data,
        rawHeader: Data
    ) throws {
        guard flags == S3CryptoConstants.lpe2FlagNone || flags == S3CryptoConstants.lpe2FlagZlib else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Unsupported LPE2 flags \(flags)")
        }
        guard signerKind == S3CryptoConstants.lpe2SignerAdmin || signerKind == S3CryptoConstants.lpe2SignerDevice else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Unsupported LPE2 signerKind \(signerKind)")
        }
        let checkedSlot = try requireHex32(
            signerSlotIdHex,
            field: "signer_slot_id",
            allowAllZero: signerKind == S3CryptoConstants.lpe2SignerAdmin
        )
        if signerKind == S3CryptoConstants.lpe2SignerAdmin && checkedSlot != S3CryptoConstants.lpe2AdminSlotHex {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Admin LPE2 must use all-zero signer_slot_id")
        }
        guard objSalt.count == 16, nonce.count == 12, rawHeader.count == S3CryptoConstants.lpe2HeaderLen else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Invalid LPE2 header lengths")
        }
        self.flags = flags
        self.signerKind = signerKind
        self.signerSlotIdHex = checkedSlot
        self.objSalt = objSalt
        self.nonce = nonce
        self.rawHeader = rawHeader
    }
}

public struct LPB2UploadPlan: Sendable, Equatable {
    public let vaultId: String
    public let plainSha256: String
    public let totalPlainSize: Int64
    public let relKey: String
    public let plainChunkSize: UInt32
    public let chunkCount: Int64
    public let expectedCiphertextSize: Int64
    public let blobSalt: Data
    public let noncePrefix: Data
    public let headerBytes: Data

    public init(
        vaultId: String,
        plainSha256: String,
        totalPlainSize: Int64,
        relKey: String,
        plainChunkSize: UInt32,
        chunkCount: Int64,
        expectedCiphertextSize: Int64,
        blobSalt: Data,
        noncePrefix: Data,
        headerBytes: Data
    ) throws {
        self.vaultId = try requireHex32(vaultId, field: "vault_id")
        self.plainSha256 = try validateSha256(plainSha256, code: "INVALID_LPB2")
        guard totalPlainSize >= 0 && totalPlainSize <= S3CryptoConstants.lpb2MaxBlobBytes else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SIZE_LIMIT", detail: "LPB2 size outside [0, 512 MiB]")
        }
        guard plainChunkSize == S3CryptoConstants.lpb2PlainChunkSize else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "LPB2 chunk size must be 4 MiB")
        }
        let pcs = Int64(plainChunkSize)
        let expChunks: Int64 = totalPlainSize == 0 ? 1 : (totalPlainSize + pcs - 1) / pcs
        guard chunkCount == expChunks && chunkCount >= 1 && chunkCount <= S3CryptoConstants.lpb2MaxChunks else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "LPB2 chunkCount mismatch")
        }
        let expCt = Int64(S3CryptoConstants.lpb2HeaderLen) + totalPlainSize + Int64(S3CryptoConstants.lpb2TagLen) * chunkCount
        guard expectedCiphertextSize == expCt else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "LPB2 ciphertext size mismatch")
        }
        guard blobSalt.count == 16, noncePrefix.count == 8, headerBytes.count == S3CryptoConstants.lpb2HeaderLen else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "LPB2 header material mismatch")
        }
        _ = try validateS3RelKey(relKey)
        self.totalPlainSize = totalPlainSize
        self.relKey = relKey
        self.plainChunkSize = plainChunkSize
        self.chunkCount = chunkCount
        self.expectedCiphertextSize = expectedCiphertextSize
        self.blobSalt = blobSalt
        self.noncePrefix = noncePrefix
        self.headerBytes = headerBytes
    }
}

public struct VerifiedBlobResult: Sendable, Equatable {
    public let relKey: String
    public let partition: String
    public let plainSha256: String
    public let plainSize: Int64
    public let ciphertextSize: Int64
    public let chunkCount: Int64

    public init(
        relKey: String,
        partition: String,
        plainSha256: String,
        plainSize: Int64,
        ciphertextSize: Int64,
        chunkCount: Int64
    ) {
        self.relKey = relKey
        self.partition = partition
        self.plainSha256 = plainSha256
        self.plainSize = plainSize
        self.ciphertextSize = ciphertextSize
        self.chunkCount = chunkCount
    }
}

// MARK: - Trust Chain Models (DeviceCert, HandoverAuth, DeviceRoster, Snapshot)

public enum S3ObjectKind: String, Sendable, Equatable {
    case deviceRoster = "device_roster"
    case rosterArchive = "roster_archive"
    case deviceManifest = "device_manifest"
    case deviceSegment = "device_segment"
    case snapshotLatest = "snapshot_latest"
    case snapshotMeta = "snapshot_meta"
    case snapshotPart = "snapshot_part"
}

public enum RosterDeviceStatus: String, Sendable, Equatable {
    case active
    case retired
    case revoked
}

public struct DeviceCert: Sendable, Equatable {
    public let certVersion: Int64
    public let vaultId: String
    public let slotId: String
    public let instanceId: String
    public let devicePubkeyB64: String
    public let devicePubkeyBytes: Data
    public let role: SyncRole
    public let issuedTerm: Int64
    public let signatureB64: String
    public let signatureBytes: Data

    public init(
        certVersion: Int64 = S3CryptoConstants.certVersion,
        vaultId: String,
        slotId: String,
        instanceId: String,
        devicePubkeyB64: String,
        role: SyncRole,
        issuedTerm: Int64,
        signatureB64: String
    ) throws {
        guard certVersion == S3CryptoConstants.certVersion else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_DEVICE_CERT", detail: "Unsupported cert_version \(certVersion)")
        }
        self.certVersion = certVersion
        self.vaultId = try requireHex32(vaultId, field: "cert.vault_id")
        self.slotId = try requireHex32(slotId, field: "cert.slot_id")
        self.instanceId = try requireIdentifier(instanceId, label: "cert.instance_id")
        self.devicePubkeyB64 = devicePubkeyB64
        self.devicePubkeyBytes = try decodeStrictBase64(devicePubkeyB64, field: "cert.device_pubkey_b64", expectedLen: 32)
        self.role = role
        guard issuedTerm >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_DEVICE_CERT", detail: "cert.issued_term must be >= 1")
        }
        self.issuedTerm = issuedTerm
        self.signatureB64 = signatureB64
        self.signatureBytes = try decodeStrictBase64(signatureB64, field: "cert.signature_b64", expectedLen: 64)
    }

    public func bodyJSONValue() -> JSONValue {
        .object([
            (key: "cert_version", value: .int(certVersion)),
            (key: "device_pubkey_b64", value: .string(devicePubkeyB64)),
            (key: "instance_id", value: .string(instanceId)),
            (key: "issued_term", value: .int(issuedTerm)),
            (key: "role", value: .string(role.rawValue)),
            (key: "slot_id", value: .string(slotId)),
            (key: "vault_id", value: .string(vaultId)),
        ])
    }

    public func signingMessage() throws -> Data {
        var msg = S3CryptoConstants.certSigPrefix
        msg.append(Data(try CanonicalJSON.encodeValue(bodyJSONValue()).utf8))
        return msg
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "cert_version", value: .int(certVersion)),
            (key: "device_pubkey_b64", value: .string(devicePubkeyB64)),
            (key: "instance_id", value: .string(instanceId)),
            (key: "issued_term", value: .int(issuedTerm)),
            (key: "role", value: .string(role.rawValue)),
            (key: "signature_b64", value: .string(signatureB64)),
            (key: "slot_id", value: .string(slotId)),
            (key: "vault_id", value: .string(vaultId)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> DeviceCert {
        try requireObjectFields(
            obj,
            expected: [
                "cert_version", "vault_id", "slot_id", "instance_id",
                "device_pubkey_b64", "role", "issued_term", "signature_b64",
            ],
            code: "INVALID_DEVICE_CERT"
        )
        let roleRaw = try requireJSONString(obj, "role", code: "INVALID_DEVICE_CERT")
        guard let role = SyncRole(rawValue: roleRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_DEVICE_CERT", detail: "Invalid role '\(roleRaw)'")
        }
        return try DeviceCert(
            certVersion: try requireJSONInt(obj, "cert_version", code: "INVALID_DEVICE_CERT"),
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_DEVICE_CERT"),
            slotId: try requireJSONString(obj, "slot_id", code: "INVALID_DEVICE_CERT"),
            instanceId: try requireJSONString(obj, "instance_id", code: "INVALID_DEVICE_CERT"),
            devicePubkeyB64: try requireJSONString(obj, "device_pubkey_b64", code: "INVALID_DEVICE_CERT"),
            role: role,
            issuedTerm: try requireJSONInt(obj, "issued_term", code: "INVALID_DEVICE_CERT"),
            signatureB64: try requireJSONString(obj, "signature_b64", code: "INVALID_DEVICE_CERT")
        )
    }
}

public struct CommitCheckpoint: Sendable, Equatable {
    public let throughSeq: Int64
    public let lastCommitId: String?
    public let lastCommitDigest: String?

    public init(throughSeq: Int64, lastCommitId: String?, lastCommitDigest: String?) throws {
        guard throughSeq >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_CHECKPOINT", detail: "through_seq must be >= 0")
        }
        if throughSeq == 0 {
            guard lastCommitId == nil && lastCommitDigest == nil else {
                throw SyncCoreError.dataIntegrity(
                    code: "INVALID_CHECKPOINT",
                    detail: "Genesis CommitCheckpoint (through_seq=0) must have nil commit_id & commit_digest"
                )
            }
            self.throughSeq = 0
            self.lastCommitId = nil
            self.lastCommitDigest = nil
        } else {
            guard let cid = lastCommitId, let cdig = lastCommitDigest else {
                throw SyncCoreError.dataIntegrity(
                    code: "INVALID_CHECKPOINT",
                    detail: "Non-genesis CommitCheckpoint requires commit_id & commit_digest"
                )
            }
            self.throughSeq = throughSeq
            self.lastCommitId = try requireIdentifier(cid, label: "checkpoint.last_commit_id")
            self.lastCommitDigest = try validateSha256(cdig, code: "INVALID_CHECKPOINT")
        }
    }

    public static func genesis() -> CommitCheckpoint {
        // swiftlint:disable:next force_try
        try! CommitCheckpoint(throughSeq: 0, lastCommitId: nil, lastCommitDigest: nil)
    }

    public var isGenesis: Bool { throughSeq == 0 }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "last_commit_digest", value: lastCommitDigest.map { .string($0) } ?? .null),
            (key: "last_commit_id", value: lastCommitId.map { .string($0) } ?? .null),
            (key: "through_seq", value: .int(throughSeq)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> CommitCheckpoint {
        try requireObjectFields(obj, expected: ["through_seq", "last_commit_id", "last_commit_digest"], code: "INVALID_CHECKPOINT")
        return try CommitCheckpoint(
            throughSeq: try requireJSONInt(obj, "through_seq", code: "INVALID_CHECKPOINT"),
            lastCommitId: try requireJSONOptionalString(obj, "last_commit_id", code: "INVALID_CHECKPOINT"),
            lastCommitDigest: try requireJSONOptionalString(obj, "last_commit_digest", code: "INVALID_CHECKPOINT")
        )
    }
}

public struct SnapshotAuthorizedRef: Sendable, Equatable, Codable {
    public let primaryTerm: Int64
    public let snapshotId: String
    public let metaDigest: String

    enum CodingKeys: String, CodingKey {
        case primaryTerm = "primary_term"
        case snapshotId = "snapshot_id"
        case metaDigest = "meta_digest"
    }

    public init(primaryTerm: Int64, snapshotId: String, metaDigest: String) throws {
        guard primaryTerm >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_REF", detail: "primary_term must be >= 1")
        }
        self.primaryTerm = primaryTerm
        self.snapshotId = try requireIdentifier(snapshotId, label: "snapshot_ref.snapshot_id")
        self.metaDigest = try validateSha256(metaDigest, code: "INVALID_SNAPSHOT_REF")
    }

    public func metaRelKey() throws -> String {
        try snapshotMetaRelKey(term: primaryTerm, snapshotId: snapshotId)
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "meta_digest", value: .string(metaDigest)),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "snapshot_id", value: .string(snapshotId)),
        ])
    }

    public func toCanonicalString() throws -> String {
        try CanonicalJSON.encodeValue(toJSONValue())
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> SnapshotAuthorizedRef {
        try requireObjectFields(obj, expected: ["primary_term", "snapshot_id", "meta_digest"], code: "INVALID_SNAPSHOT_REF")
        return try SnapshotAuthorizedRef(
            primaryTerm: try requireJSONInt(obj, "primary_term", code: "INVALID_SNAPSHOT_REF"),
            snapshotId: try requireJSONString(obj, "snapshot_id", code: "INVALID_SNAPSHOT_REF"),
            metaDigest: try requireJSONString(obj, "meta_digest", code: "INVALID_SNAPSHOT_REF")
        )
    }
}

public enum FrozenHeadProofKind: String, Sendable, Codable, Equatable {
    case manifestTicket = "manifest_ticket"
    case genesisChain = "genesis_chain"
    case snapshotBaseline = "snapshot_baseline"
    case legacyV2 = "legacy_v2"
}

public struct FrozenSlotHead: Sendable, Equatable {
    public let checkpoint: CommitCheckpoint
    public let lastManifestGeneration: Int64
    public let lastManifestDigest: String?
    public let deviceName: String?
    public let proofKind: FrozenHeadProofKind
    public let recoveryBaselineRef: SnapshotAuthorizedRef?

    public init(
        checkpoint: CommitCheckpoint,
        lastManifestGeneration: Int64,
        lastManifestDigest: String?,
        deviceName: String?,
        proofKind: FrozenHeadProofKind,
        recoveryBaselineRef: SnapshotAuthorizedRef? = nil
    ) throws {
        guard lastManifestGeneration >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "last_manifest_generation must be >= 0")
        }
        if lastManifestGeneration == 0 {
            guard lastManifestDigest == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "gen=0 must have nil last_manifest_digest")
            }
            self.lastManifestDigest = nil
        } else {
            guard let dig = lastManifestDigest else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "gen>=1 requires last_manifest_digest")
            }
            self.lastManifestDigest = try validateSha256(dig, code: "INVALID_FROZEN_HEAD")
        }
        if let dn = deviceName, dn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "device_name must be non-empty when set")
        }
        switch proofKind {
        case .manifestTicket:
            guard recoveryBaselineRef == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "manifest_ticket must not carry recovery_baseline_ref")
            }
            if lastManifestGeneration == 0 && checkpoint.throughSeq > 0 {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "manifest_ticket with data commits requires gen>=1")
            }
        case .genesisChain:
            guard recoveryBaselineRef == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "genesis_chain must not carry recovery_baseline_ref")
            }
        case .snapshotBaseline:
            guard recoveryBaselineRef != nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "snapshot_baseline requires recovery_baseline_ref")
            }
        case .legacyV2:
            guard lastManifestGeneration == 0,
                  lastManifestDigest == nil,
                  deviceName == nil,
                  recoveryBaselineRef == nil
            else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "legacy_v2 must have gen=0, digest=nil, device_name=nil, recovery_baseline_ref=nil")
            }
        }
        self.checkpoint = checkpoint
        self.lastManifestGeneration = lastManifestGeneration
        self.deviceName = deviceName
        self.proofKind = proofKind
        self.recoveryBaselineRef = recoveryBaselineRef
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "checkpoint", value: checkpoint.toJSONValue()),
            (key: "device_name", value: deviceName.map { .string($0) } ?? .null),
            (key: "last_manifest_digest", value: lastManifestDigest.map { .string($0) } ?? .null),
            (key: "last_manifest_generation", value: .int(lastManifestGeneration)),
            (key: "proof_kind", value: .string(proofKind.rawValue)),
            (key: "recovery_baseline_ref", value: recoveryBaselineRef?.toJSONValue() ?? .null),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> FrozenSlotHead {
        try requireObjectFields(
            obj,
            expected: [
                "checkpoint", "last_manifest_generation", "last_manifest_digest",
                "device_name", "proof_kind", "recovery_baseline_ref",
            ],
            code: "INVALID_FROZEN_HEAD"
        )
        let pkRaw = try requireJSONString(obj, "proof_kind", code: "INVALID_FROZEN_HEAD")
        guard let pk = FrozenHeadProofKind(rawValue: pkRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "Invalid proof_kind '\(pkRaw)'")
        }
        let refObj = try requireJSONOptionalObject(obj, "recovery_baseline_ref", code: "INVALID_FROZEN_HEAD")
        return try FrozenSlotHead(
            checkpoint: try CommitCheckpoint.fromStrictObject(try requireJSONObject(obj, "checkpoint", code: "INVALID_FROZEN_HEAD")),
            lastManifestGeneration: try requireJSONInt(obj, "last_manifest_generation", code: "INVALID_FROZEN_HEAD"),
            lastManifestDigest: try requireJSONOptionalString(obj, "last_manifest_digest", code: "INVALID_FROZEN_HEAD"),
            deviceName: try requireJSONOptionalString(obj, "device_name", code: "INVALID_FROZEN_HEAD"),
            proofKind: pk,
            recoveryBaselineRef: try refObj.map { try SnapshotAuthorizedRef.fromStrictObject($0) }
        )
    }
}

public struct DeviceRetirementTicket: Sendable, Equatable {
    public let ticketVersion: Int64
    public let vaultId: String
    public let slotId: String
    public let instanceId: String
    public let role: SyncRole
    public let primaryTerm: Int64
    public let rosterGeneration: Int64
    public let rosterDigest: String
    public let manifestGeneration: Int64
    public let manifestDigest: String?
    public let finalCheckpoint: CommitCheckpoint
    public let finalSnapshotRef: SnapshotAuthorizedRef?
    public let deviceName: String
    public let signatureB64: String
    public let signatureBytes: Data

    public init(
        ticketVersion: Int64 = S3CryptoConstants.retireTicketVersion,
        vaultId: String,
        slotId: String,
        instanceId: String,
        role: SyncRole,
        primaryTerm: Int64,
        rosterGeneration: Int64,
        rosterDigest: String,
        manifestGeneration: Int64,
        manifestDigest: String?,
        finalCheckpoint: CommitCheckpoint,
        finalSnapshotRef: SnapshotAuthorizedRef?,
        deviceName: String,
        signatureB64: String
    ) throws {
        guard ticketVersion == S3CryptoConstants.retireTicketVersion else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Unsupported ticket_version")
        }
        self.ticketVersion = ticketVersion
        self.vaultId = try requireHex32(vaultId, field: "ticket.vault_id")
        self.slotId = try requireHex32(slotId, field: "ticket.slot_id")
        self.instanceId = try requireIdentifier(instanceId, label: "ticket.instance_id")
        self.role = role
        guard primaryTerm >= 1 && rosterGeneration >= 1 && manifestGeneration >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Invalid term/generation in ticket")
        }
        self.primaryTerm = primaryTerm
        self.rosterGeneration = rosterGeneration
        self.rosterDigest = try validateSha256(rosterDigest, code: "INVALID_RETIRE_TICKET")
        self.manifestGeneration = manifestGeneration
        if manifestGeneration == 0 {
            guard manifestDigest == nil && finalCheckpoint.throughSeq == 0 else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "gen=0 ticket must have nil digest & seq=0")
            }
            self.manifestDigest = nil
        } else {
            guard let mdig = manifestDigest else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "gen>=1 ticket requires manifest_digest")
            }
            self.manifestDigest = try validateSha256(mdig, code: "INVALID_RETIRE_TICKET")
        }
        if role == .windowsPrimary {
            guard let sref = finalSnapshotRef, sref.primaryTerm == primaryTerm else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Primary ticket requires matching final_snapshot_ref")
            }
        } else {
            guard finalSnapshotRef == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Mobile ticket must not carry final_snapshot_ref")
            }
        }
        guard !deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "ticket.device_name must be non-empty")
        }
        self.finalCheckpoint = finalCheckpoint
        self.finalSnapshotRef = finalSnapshotRef
        self.deviceName = deviceName
        self.signatureB64 = signatureB64
        self.signatureBytes = try decodeStrictBase64(signatureB64, field: "ticket.signature_b64", expectedLen: 64)
    }

    public func toFrozenHead() throws -> FrozenSlotHead {
        try FrozenSlotHead(
            checkpoint: finalCheckpoint,
            lastManifestGeneration: manifestGeneration,
            lastManifestDigest: manifestDigest,
            deviceName: deviceName,
            proofKind: .manifestTicket,
            recoveryBaselineRef: nil
        )
    }

    public func bodyJSONValue() -> JSONValue {
        .object([
            (key: "device_name", value: .string(deviceName)),
            (key: "final_checkpoint", value: finalCheckpoint.toJSONValue()),
            (key: "final_snapshot_ref", value: finalSnapshotRef?.toJSONValue() ?? .null),
            (key: "instance_id", value: .string(instanceId)),
            (key: "manifest_digest", value: manifestDigest.map { .string($0) } ?? .null),
            (key: "manifest_generation", value: .int(manifestGeneration)),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "role", value: .string(role.rawValue)),
            (key: "roster_digest", value: .string(rosterDigest)),
            (key: "roster_generation", value: .int(rosterGeneration)),
            (key: "slot_id", value: .string(slotId)),
            (key: "ticket_version", value: .int(ticketVersion)),
            (key: "vault_id", value: .string(vaultId)),
        ])
    }

    public func signingMessage() throws -> Data {
        var msg = S3CryptoConstants.retireTicketSigPrefix
        msg.append(Data(try CanonicalJSON.encodeValue(bodyJSONValue()).utf8))
        return msg
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "device_name", value: .string(deviceName)),
            (key: "final_checkpoint", value: finalCheckpoint.toJSONValue()),
            (key: "final_snapshot_ref", value: finalSnapshotRef?.toJSONValue() ?? .null),
            (key: "instance_id", value: .string(instanceId)),
            (key: "manifest_digest", value: manifestDigest.map { .string($0) } ?? .null),
            (key: "manifest_generation", value: .int(manifestGeneration)),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "role", value: .string(role.rawValue)),
            (key: "roster_digest", value: .string(rosterDigest)),
            (key: "roster_generation", value: .int(rosterGeneration)),
            (key: "signature_b64", value: .string(signatureB64)),
            (key: "slot_id", value: .string(slotId)),
            (key: "ticket_version", value: .int(ticketVersion)),
            (key: "vault_id", value: .string(vaultId)),
        ])
    }

    public func toCanonicalBytes() throws -> Data {
        Data(try CanonicalJSON.encodeValue(toJSONValue()).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> DeviceRetirementTicket {
        try fromStrictObject(try parseStrictControlJSON(data))
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> DeviceRetirementTicket {
        try requireObjectFields(
            obj,
            expected: [
                "ticket_version", "vault_id", "slot_id", "instance_id", "role",
                "primary_term", "roster_generation", "roster_digest",
                "manifest_generation", "manifest_digest", "final_checkpoint",
                "final_snapshot_ref", "device_name", "signature_b64",
            ],
            code: "INVALID_RETIRE_TICKET"
        )
        let roleRaw = try requireJSONString(obj, "role", code: "INVALID_RETIRE_TICKET")
        guard let role = SyncRole(rawValue: roleRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Invalid role '\(roleRaw)'")
        }
        let srefObj = try requireJSONOptionalObject(obj, "final_snapshot_ref", code: "INVALID_RETIRE_TICKET")
        return try DeviceRetirementTicket(
            ticketVersion: try requireJSONInt(obj, "ticket_version", code: "INVALID_RETIRE_TICKET"),
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_RETIRE_TICKET"),
            slotId: try requireJSONString(obj, "slot_id", code: "INVALID_RETIRE_TICKET"),
            instanceId: try requireJSONString(obj, "instance_id", code: "INVALID_RETIRE_TICKET"),
            role: role,
            primaryTerm: try requireJSONInt(obj, "primary_term", code: "INVALID_RETIRE_TICKET"),
            rosterGeneration: try requireJSONInt(obj, "roster_generation", code: "INVALID_RETIRE_TICKET"),
            rosterDigest: try requireJSONString(obj, "roster_digest", code: "INVALID_RETIRE_TICKET"),
            manifestGeneration: try requireJSONInt(obj, "manifest_generation", code: "INVALID_RETIRE_TICKET"),
            manifestDigest: try requireJSONOptionalString(obj, "manifest_digest", code: "INVALID_RETIRE_TICKET"),
            finalCheckpoint: try CommitCheckpoint.fromStrictObject(try requireJSONObject(obj, "final_checkpoint", code: "INVALID_RETIRE_TICKET")),
            finalSnapshotRef: try srefObj.map { try SnapshotAuthorizedRef.fromStrictObject($0) },
            deviceName: try requireJSONString(obj, "device_name", code: "INVALID_RETIRE_TICKET"),
            signatureB64: try requireJSONString(obj, "signature_b64", code: "INVALID_RETIRE_TICKET")
        )
    }
}

public struct HandoverAuth: Sendable, Equatable {
    public let authVersion: Int64
    public let vaultId: String
    public let fromSlotId: String
    public let toSlotId: String
    public let fromTerm: Int64
    public let toTerm: Int64
    public let prevRosterDigest: String
    public let oldPrimaryStatus: RosterDeviceStatus
    public let oldPrimaryFinalCheckpoint: CommitCheckpoint?
    public let oldPrimaryFinalSnapshotDigest: String?
    public let oldPrimaryFinalHead: FrozenSlotHead?
    public let oldPrimaryFinalSnapshotRef: SnapshotAuthorizedRef?
    public let signatureB64: String
    public let signatureBytes: Data

    public init(
        authVersion: Int64 = 1,
        vaultId: String,
        fromSlotId: String,
        toSlotId: String,
        fromTerm: Int64,
        toTerm: Int64,
        prevRosterDigest: String,
        oldPrimaryStatus: RosterDeviceStatus,
        oldPrimaryFinalCheckpoint: CommitCheckpoint? = nil,
        oldPrimaryFinalSnapshotDigest: String? = nil,
        oldPrimaryFinalHead: FrozenSlotHead? = nil,
        oldPrimaryFinalSnapshotRef: SnapshotAuthorizedRef? = nil,
        signatureB64: String
    ) throws {
        guard authVersion == 1 || authVersion == 2 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "Unsupported auth_version \(authVersion)")
        }
        self.authVersion = authVersion
        self.vaultId = try requireHex32(vaultId, field: "handover.vault_id")
        self.fromSlotId = try requireHex32(fromSlotId, field: "handover.from_slot_id")
        self.toSlotId = try requireHex32(toSlotId, field: "handover.to_slot_id")
        guard self.fromSlotId != self.toSlotId else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "from_slot_id and to_slot_id must differ")
        }
        guard fromTerm >= 1 && toTerm == fromTerm + 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "Handover must strictly increment term by +1")
        }
        guard oldPrimaryStatus == .retired || oldPrimaryStatus == .revoked else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "old_primary_status must be retired or revoked")
        }
        self.fromTerm = fromTerm
        self.toTerm = toTerm
        self.prevRosterDigest = try validateSha256(prevRosterDigest, code: "INVALID_HANDOVER")
        self.oldPrimaryStatus = oldPrimaryStatus

        if authVersion == 1 {
            guard oldPrimaryFinalHead == nil && oldPrimaryFinalSnapshotRef == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "HandoverAuth v1 must not carry v2 fields")
            }
            if oldPrimaryStatus == .retired {
                guard oldPrimaryFinalCheckpoint != nil && oldPrimaryFinalSnapshotDigest != nil else {
                    throw SyncCoreError.dataIntegrity(
                        code: "INVALID_HANDOVER",
                        detail: "Normal primary retirement handover MUST freeze final_checkpoint and final_snapshot_digest"
                    )
                }
            }
            self.oldPrimaryFinalCheckpoint = oldPrimaryFinalCheckpoint
            self.oldPrimaryFinalSnapshotDigest = try oldPrimaryFinalSnapshotDigest.map {
                try validateSha256($0, code: "INVALID_HANDOVER")
            }
            self.oldPrimaryFinalHead = nil
            self.oldPrimaryFinalSnapshotRef = nil
        } else {
            guard oldPrimaryFinalSnapshotDigest == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "HandoverAuth v2 uses old_primary_final_snapshot_ref")
            }
            if let head = oldPrimaryFinalHead {
                guard head.proofKind != .legacyV2 else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "HandoverAuth v2 forbids legacy_v2 proof_kind")
                }
                if let cp = oldPrimaryFinalCheckpoint {
                    guard cp == head.checkpoint else {
                        throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "final_checkpoint mismatches final_head.checkpoint")
                    }
                }
            } else if oldPrimaryFinalCheckpoint != nil {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "HandoverAuth v2 requires final_head")
            }
            if oldPrimaryStatus == .retired {
                guard let head = oldPrimaryFinalHead, head.proofKind == .manifestTicket, oldPrimaryFinalSnapshotRef != nil else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "Normal v2 primary retirement requires manifest_ticket head & final_snapshot_ref")
                }
            }
            if let sref = oldPrimaryFinalSnapshotRef, sref.primaryTerm != fromTerm {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "final_snapshot_ref.primary_term != from_term")
            }
            self.oldPrimaryFinalHead = oldPrimaryFinalHead
            self.oldPrimaryFinalCheckpoint = oldPrimaryFinalHead?.checkpoint
            self.oldPrimaryFinalSnapshotDigest = nil
            self.oldPrimaryFinalSnapshotRef = oldPrimaryFinalSnapshotRef
        }
        self.signatureB64 = signatureB64
        self.signatureBytes = try decodeStrictBase64(signatureB64, field: "handover.signature_b64", expectedLen: 64)
    }

    public func bodyJSONValue() -> JSONValue {
        if authVersion == 1 {
            return .object([
                (key: "from_slot_id", value: .string(fromSlotId)),
                (key: "from_term", value: .int(fromTerm)),
                (key: "old_primary_final_checkpoint", value: oldPrimaryFinalCheckpoint?.toJSONValue() ?? .null),
                (key: "old_primary_final_snapshot_digest", value: oldPrimaryFinalSnapshotDigest.map { .string($0) } ?? .null),
                (key: "old_primary_status", value: .string(oldPrimaryStatus.rawValue)),
                (key: "prev_roster_digest", value: .string(prevRosterDigest)),
                (key: "to_slot_id", value: .string(toSlotId)),
                (key: "to_term", value: .int(toTerm)),
                (key: "vault_id", value: .string(vaultId)),
            ])
        }
        return .object([
            (key: "auth_version", value: .int(2)),
            (key: "from_slot_id", value: .string(fromSlotId)),
            (key: "from_term", value: .int(fromTerm)),
            (key: "old_primary_final_head", value: oldPrimaryFinalHead?.toJSONValue() ?? .null),
            (key: "old_primary_final_snapshot_ref", value: oldPrimaryFinalSnapshotRef?.toJSONValue() ?? .null),
            (key: "old_primary_status", value: .string(oldPrimaryStatus.rawValue)),
            (key: "prev_roster_digest", value: .string(prevRosterDigest)),
            (key: "to_slot_id", value: .string(toSlotId)),
            (key: "to_term", value: .int(toTerm)),
            (key: "vault_id", value: .string(vaultId)),
        ])
    }

    public func signingMessage() throws -> Data {
        var msg = S3CryptoConstants.handoverSigPrefix
        msg.append(Data(try CanonicalJSON.encodeValue(bodyJSONValue()).utf8))
        return msg
    }

    public func toJSONValue() -> JSONValue {
        if authVersion == 1 {
            return .object([
                (key: "from_slot_id", value: .string(fromSlotId)),
                (key: "from_term", value: .int(fromTerm)),
                (key: "old_primary_final_checkpoint", value: oldPrimaryFinalCheckpoint?.toJSONValue() ?? .null),
                (key: "old_primary_final_snapshot_digest", value: oldPrimaryFinalSnapshotDigest.map { .string($0) } ?? .null),
                (key: "old_primary_status", value: .string(oldPrimaryStatus.rawValue)),
                (key: "prev_roster_digest", value: .string(prevRosterDigest)),
                (key: "signature_b64", value: .string(signatureB64)),
                (key: "to_slot_id", value: .string(toSlotId)),
                (key: "to_term", value: .int(toTerm)),
                (key: "vault_id", value: .string(vaultId)),
            ])
        }
        return .object([
            (key: "auth_version", value: .int(2)),
            (key: "from_slot_id", value: .string(fromSlotId)),
            (key: "from_term", value: .int(fromTerm)),
            (key: "old_primary_final_head", value: oldPrimaryFinalHead?.toJSONValue() ?? .null),
            (key: "old_primary_final_snapshot_ref", value: oldPrimaryFinalSnapshotRef?.toJSONValue() ?? .null),
            (key: "old_primary_status", value: .string(oldPrimaryStatus.rawValue)),
            (key: "prev_roster_digest", value: .string(prevRosterDigest)),
            (key: "signature_b64", value: .string(signatureB64)),
            (key: "to_slot_id", value: .string(toSlotId)),
            (key: "to_term", value: .int(toTerm)),
            (key: "vault_id", value: .string(vaultId)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> HandoverAuth {
        if obj["auth_version"] != nil {
            let av = try requireJSONInt(obj, "auth_version", code: "INVALID_HANDOVER")
            guard av == 2 else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "Unsupported HandoverAuth auth_version \(av)")
            }
            try requireObjectFields(
                obj,
                expected: [
                    "auth_version", "vault_id", "from_slot_id", "to_slot_id", "from_term", "to_term",
                    "prev_roster_digest", "old_primary_status", "old_primary_final_head",
                    "old_primary_final_snapshot_ref", "signature_b64",
                ],
                code: "INVALID_HANDOVER"
            )
            let stRaw = try requireJSONString(obj, "old_primary_status", code: "INVALID_HANDOVER")
            guard let st = RosterDeviceStatus(rawValue: stRaw) else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "Invalid old_primary_status")
            }
            let headObj = try requireJSONOptionalObject(obj, "old_primary_final_head", code: "INVALID_HANDOVER")
            let srefObj = try requireJSONOptionalObject(obj, "old_primary_final_snapshot_ref", code: "INVALID_HANDOVER")
            let head = try headObj.map { try FrozenSlotHead.fromStrictObject($0) }
            let sref = try srefObj.map { try SnapshotAuthorizedRef.fromStrictObject($0) }
            return try HandoverAuth(
                authVersion: 2,
                vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_HANDOVER"),
                fromSlotId: try requireJSONString(obj, "from_slot_id", code: "INVALID_HANDOVER"),
                toSlotId: try requireJSONString(obj, "to_slot_id", code: "INVALID_HANDOVER"),
                fromTerm: try requireJSONInt(obj, "from_term", code: "INVALID_HANDOVER"),
                toTerm: try requireJSONInt(obj, "to_term", code: "INVALID_HANDOVER"),
                prevRosterDigest: try requireJSONString(obj, "prev_roster_digest", code: "INVALID_HANDOVER"),
                oldPrimaryStatus: st,
                oldPrimaryFinalCheckpoint: head?.checkpoint,
                oldPrimaryFinalSnapshotDigest: nil,
                oldPrimaryFinalHead: head,
                oldPrimaryFinalSnapshotRef: sref,
                signatureB64: try requireJSONString(obj, "signature_b64", code: "INVALID_HANDOVER")
            )
        }

        try requireObjectFields(
            obj,
            expected: [
                "vault_id", "from_slot_id", "to_slot_id", "from_term", "to_term",
                "prev_roster_digest", "old_primary_status", "old_primary_final_checkpoint",
                "old_primary_final_snapshot_digest", "signature_b64",
            ],
            code: "INVALID_HANDOVER"
        )
        let stRaw = try requireJSONString(obj, "old_primary_status", code: "INVALID_HANDOVER")
        guard let st = RosterDeviceStatus(rawValue: stRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "Invalid old_primary_status")
        }
        let cpObj = try requireJSONOptionalObject(obj, "old_primary_final_checkpoint", code: "INVALID_HANDOVER")
        let cp = try cpObj.map { try CommitCheckpoint.fromStrictObject($0) }
        return try HandoverAuth(
            authVersion: 1,
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_HANDOVER"),
            fromSlotId: try requireJSONString(obj, "from_slot_id", code: "INVALID_HANDOVER"),
            toSlotId: try requireJSONString(obj, "to_slot_id", code: "INVALID_HANDOVER"),
            fromTerm: try requireJSONInt(obj, "from_term", code: "INVALID_HANDOVER"),
            toTerm: try requireJSONInt(obj, "to_term", code: "INVALID_HANDOVER"),
            prevRosterDigest: try requireJSONString(obj, "prev_roster_digest", code: "INVALID_HANDOVER"),
            oldPrimaryStatus: st,
            oldPrimaryFinalCheckpoint: cp,
            oldPrimaryFinalSnapshotDigest: try requireJSONOptionalString(obj, "old_primary_final_snapshot_digest", code: "INVALID_HANDOVER"),
            signatureB64: try requireJSONString(obj, "signature_b64", code: "INVALID_HANDOVER")
        )
    }
}

public enum RosterEntryFormat: String, Sendable, Equatable {
    case v2
    case v3
}

public struct RosterDeviceEntry: Sendable, Equatable {
    public let slotId: String
    public let instanceId: String
    public let role: SyncRole
    public let devicePubkeyB64: String
    public let status: RosterDeviceStatus
    public let cert: DeviceCert
    public let finalCheckpoint: CommitCheckpoint?
    public let finalSnapshotDigest: String?
    public let finalHead: FrozenSlotHead?
    public let finalSnapshotRef: SnapshotAuthorizedRef?
    public let legacyV2FinalSnapshotDigest: String?
    public let entryFormat: RosterEntryFormat

    public init(
        slotId: String,
        instanceId: String,
        role: SyncRole,
        devicePubkeyB64: String,
        status: RosterDeviceStatus,
        cert: DeviceCert,
        finalCheckpoint: CommitCheckpoint? = nil,
        finalSnapshotDigest: String? = nil,
        finalHead: FrozenSlotHead? = nil,
        finalSnapshotRef: SnapshotAuthorizedRef? = nil,
        legacyV2FinalSnapshotDigest: String? = nil,
        entryFormat: RosterEntryFormat = .v2
    ) throws {
        self.slotId = try requireHex32(slotId, field: "entry.slot_id")
        self.instanceId = try requireIdentifier(instanceId, label: "entry.instance_id")
        self.role = role
        _ = try decodeStrictBase64(devicePubkeyB64, field: "entry.device_pubkey_b64", expectedLen: 32)
        self.devicePubkeyB64 = devicePubkeyB64
        self.status = status
        self.cert = cert
        self.entryFormat = entryFormat
        guard cert.slotId == self.slotId,
              cert.instanceId == self.instanceId,
              cert.role == self.role,
              cert.devicePubkeyB64 == self.devicePubkeyB64
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Roster entry mismatches embedded DeviceCert")
        }

        if entryFormat == .v2 {
            guard finalHead == nil && finalSnapshotRef == nil && legacyV2FinalSnapshotDigest == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "v2 entry must not carry v3 fields")
            }
            if status == .active && (finalCheckpoint != nil || finalSnapshotDigest != nil) {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Active slot must not have frozen final fields")
            }
            if status == .retired {
                guard finalCheckpoint != nil else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Retired slot must carry final_checkpoint")
                }
                if role == .windowsPrimary && finalSnapshotDigest == nil {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Retired primary must carry final_snapshot_digest")
                }
            }
            if role != .windowsPrimary && finalSnapshotDigest != nil {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Non-primary slot must not carry final_snapshot_digest")
            }
            self.finalCheckpoint = finalCheckpoint
            self.finalSnapshotDigest = try finalSnapshotDigest.map { try validateSha256($0, code: "INVALID_ROSTER") }
            self.finalHead = nil
            self.finalSnapshotRef = nil
            self.legacyV2FinalSnapshotDigest = nil
        } else {
            guard finalSnapshotDigest == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "v3 entry uses final_snapshot_ref or legacy_v2_final_snapshot_digest")
            }
            if let fh = finalHead {
                if let cp = finalCheckpoint {
                    guard cp == fh.checkpoint else {
                        throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "v3 final_checkpoint mismatches final_head.checkpoint")
                    }
                }
            } else if finalCheckpoint != nil {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "v3 entry requires final_head when final_checkpoint set")
            }
            if status == .active && (finalHead != nil || finalSnapshotRef != nil || legacyV2FinalSnapshotDigest != nil) {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Active v3 slot must not have frozen fields")
            }
            if role != .windowsPrimary && (finalSnapshotRef != nil || legacyV2FinalSnapshotDigest != nil) {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Non-primary v3 slot must not carry snapshot refs")
            }
            guard !(finalSnapshotRef != nil && legacyV2FinalSnapshotDigest != nil) else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "final_snapshot_ref and legacy_v2_final_snapshot_digest are mutually exclusive")
            }
            if let sref = finalSnapshotRef, sref.primaryTerm != cert.issuedTerm {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "final_snapshot_ref.primary_term != cert.issued_term")
            }
            let validatedLegacy = try legacyV2FinalSnapshotDigest.map { try validateSha256($0, code: "INVALID_ROSTER") }
            if validatedLegacy != nil {
                if let fh = finalHead, fh.proofKind != .legacyV2 {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "legacy_v2_final_snapshot_digest forbidden with non-legacy_v2 head")
                }
                if finalHead == nil && status != .revoked {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "legacy_v2_final_snapshot_digest without head allowed only on revoked primary")
                }
            }
            if status == .retired {
                guard let fh = finalHead, (fh.proofKind == .manifestTicket || fh.proofKind == .legacyV2) else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Retired v3 entry requires manifest_ticket or legacy_v2 final_head")
                }
                if role == .windowsPrimary {
                    if fh.proofKind == .manifestTicket {
                        guard finalSnapshotRef != nil else {
                            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Retired v3 primary requires final_snapshot_ref")
                        }
                    } else {
                        guard validatedLegacy != nil else {
                            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Retired legacy_v2 primary requires legacy_v2_final_snapshot_digest")
                        }
                    }
                }
            }
            self.finalHead = finalHead
            self.finalCheckpoint = finalHead?.checkpoint
            self.finalSnapshotDigest = nil
            self.finalSnapshotRef = finalSnapshotRef
            self.legacyV2FinalSnapshotDigest = validatedLegacy
        }
    }

    public var effectiveFinalCheckpoint: CommitCheckpoint? {
        entryFormat == .v3 ? finalHead?.checkpoint : finalCheckpoint
    }

    public var effectiveFinalSnapshotDigest: String? {
        if entryFormat == .v3 {
            return finalSnapshotRef?.metaDigest ?? legacyV2FinalSnapshotDigest
        }
        return finalSnapshotDigest
    }

    public func toJSONValue() -> JSONValue {
        if entryFormat == .v3 {
            return .object([
                (key: "cert", value: cert.toJSONValue()),
                (key: "device_pubkey_b64", value: .string(devicePubkeyB64)),
                (key: "final_head", value: finalHead?.toJSONValue() ?? .null),
                (key: "final_snapshot_ref", value: finalSnapshotRef?.toJSONValue() ?? .null),
                (key: "instance_id", value: .string(instanceId)),
                (key: "legacy_v2_final_snapshot_digest", value: legacyV2FinalSnapshotDigest.map { .string($0) } ?? .null),
                (key: "role", value: .string(role.rawValue)),
                (key: "slot_id", value: .string(slotId)),
                (key: "status", value: .string(status.rawValue)),
            ])
        }
        return .object([
            (key: "cert", value: cert.toJSONValue()),
            (key: "device_pubkey_b64", value: .string(devicePubkeyB64)),
            (key: "final_checkpoint", value: finalCheckpoint?.toJSONValue() ?? .null),
            (key: "final_snapshot_digest", value: finalSnapshotDigest.map { .string($0) } ?? .null),
            (key: "instance_id", value: .string(instanceId)),
            (key: "role", value: .string(role.rawValue)),
            (key: "slot_id", value: .string(slotId)),
            (key: "status", value: .string(status.rawValue)),
        ])
    }

    public static func fromStrictObject(
        _ obj: [String: StrictJSONValue],
        entryFormat: RosterEntryFormat = .v2
    ) throws -> RosterDeviceEntry {
        if entryFormat == .v3 {
            try requireObjectFields(
                obj,
                expected: [
                    "slot_id", "instance_id", "role", "device_pubkey_b64",
                    "status", "cert", "final_head", "final_snapshot_ref",
                    "legacy_v2_final_snapshot_digest",
                ],
                code: "INVALID_ROSTER"
            )
            let roleRaw = try requireJSONString(obj, "role", code: "INVALID_ROSTER")
            let stRaw = try requireJSONString(obj, "status", code: "INVALID_ROSTER")
            guard let role = SyncRole(rawValue: roleRaw), let st = RosterDeviceStatus(rawValue: stRaw) else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Invalid role/status in v3 RosterDeviceEntry")
            }
            let fhObj = try requireJSONOptionalObject(obj, "final_head", code: "INVALID_ROSTER")
            let srefObj = try requireJSONOptionalObject(obj, "final_snapshot_ref", code: "INVALID_ROSTER")
            let fh = try fhObj.map { try FrozenSlotHead.fromStrictObject($0) }
            let sref = try srefObj.map { try SnapshotAuthorizedRef.fromStrictObject($0) }
            return try RosterDeviceEntry(
                slotId: try requireJSONString(obj, "slot_id", code: "INVALID_ROSTER"),
                instanceId: try requireJSONString(obj, "instance_id", code: "INVALID_ROSTER"),
                role: role,
                devicePubkeyB64: try requireJSONString(obj, "device_pubkey_b64", code: "INVALID_ROSTER"),
                status: st,
                cert: try DeviceCert.fromStrictObject(try requireJSONObject(obj, "cert", code: "INVALID_ROSTER")),
                finalCheckpoint: fh?.checkpoint,
                finalSnapshotDigest: nil,
                finalHead: fh,
                finalSnapshotRef: sref,
                legacyV2FinalSnapshotDigest: try requireJSONOptionalString(obj, "legacy_v2_final_snapshot_digest", code: "INVALID_ROSTER"),
                entryFormat: .v3
            )
        }

        try requireObjectFields(
            obj,
            expected: [
                "slot_id", "instance_id", "role", "device_pubkey_b64",
                "status", "cert", "final_checkpoint", "final_snapshot_digest",
            ],
            code: "INVALID_ROSTER"
        )
        let roleRaw = try requireJSONString(obj, "role", code: "INVALID_ROSTER")
        let stRaw = try requireJSONString(obj, "status", code: "INVALID_ROSTER")
        guard let role = SyncRole(rawValue: roleRaw), let st = RosterDeviceStatus(rawValue: stRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Invalid role/status in RosterDeviceEntry")
        }
        let cpObj = try requireJSONOptionalObject(obj, "final_checkpoint", code: "INVALID_ROSTER")
        return try RosterDeviceEntry(
            slotId: try requireJSONString(obj, "slot_id", code: "INVALID_ROSTER"),
            instanceId: try requireJSONString(obj, "instance_id", code: "INVALID_ROSTER"),
            role: role,
            devicePubkeyB64: try requireJSONString(obj, "device_pubkey_b64", code: "INVALID_ROSTER"),
            status: st,
            cert: try DeviceCert.fromStrictObject(try requireJSONObject(obj, "cert", code: "INVALID_ROSTER")),
            finalCheckpoint: try cpObj.map { try CommitCheckpoint.fromStrictObject($0) },
            finalSnapshotDigest: try requireJSONOptionalString(obj, "final_snapshot_digest", code: "INVALID_ROSTER"),
            entryFormat: .v2
        )
    }
}

public struct DeviceRoster: Sendable, Equatable {
    public let format: String
    public let vaultId: String
    public let protocolVersion: Int64
    public let schemaVersion: Int64
    public let registeredTablesHash: String
    public let rosterGeneration: Int64
    public let prevRosterDigest: String?
    public let primaryTerm: Int64
    public let activePrimarySlotId: String
    public let devices: [RosterDeviceEntry]
    public let handoverAuth: HandoverAuth?

    public init(
        format: String = S3CryptoConstants.rosterFormat,
        vaultId: String,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        rosterGeneration: Int64,
        prevRosterDigest: String?,
        primaryTerm: Int64,
        activePrimarySlotId: String,
        devices: [RosterDeviceEntry],
        handoverAuth: HandoverAuth? = nil
    ) throws {
        guard format == S3CryptoConstants.rosterFormatV2 || format == S3CryptoConstants.rosterFormatV3 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Unsupported roster format '\(format)'")
        }
        let expectedEntryFmt: RosterEntryFormat = (format == S3CryptoConstants.rosterFormatV3) ? .v3 : .v2
        let vid = try requireHex32(vaultId, field: "roster.vault_id")
        guard protocolVersion >= 1 && schemaVersion >= 1 && rosterGeneration >= 1 && primaryTerm >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Roster version/generation/term must be >= 1")
        }
        if rosterGeneration == 1 && prevRosterDigest != nil {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Genesis roster must have prev_roster_digest=nil")
        }
        if rosterGeneration > 1 && prevRosterDigest == nil {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Non-genesis roster requires prev_roster_digest")
        }
        if let pd = prevRosterDigest {
            self.prevRosterDigest = try validateSha256(pd, code: "INVALID_ROSTER")
        } else {
            self.prevRosterDigest = nil
        }
        let ap = try requireHex32(activePrimarySlotId, field: "roster.active_primary_slot_id")
        guard !devices.isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Roster devices must be non-empty")
        }
        if let ho = handoverAuth {
            let expectedHoVer: Int64 = (expectedEntryFmt == .v3) ? 2 : 1
            guard ho.authVersion == expectedHoVer else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Roster format mismatches handover_auth version")
            }
        }
        var seenSlots: Set<String> = []
        var seenPubs: Set<String> = []
        var activePrimaries: [RosterDeviceEntry] = []
        for entry in devices {
            guard entry.entryFormat == expectedEntryFmt else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Entry format mismatches roster format")
            }
            guard entry.cert.vaultId == vid else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Cert vault_id mismatches roster")
            }
            guard seenSlots.insert(entry.slotId).inserted else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Duplicate slot_id in roster")
            }
            guard seenPubs.insert(entry.devicePubkeyB64).inserted else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Duplicate device_pubkey_b64 in roster")
            }
            if entry.status == .active && entry.role == .windowsPrimary {
                activePrimaries.append(entry)
            }
        }
        guard activePrimaries.count == 1,
              activePrimaries[0].slotId == ap,
              activePrimaries[0].cert.issuedTerm == primaryTerm
        else {
            throw SyncCoreError.dataIntegrity(
                code: "INVALID_ROSTER",
                detail: "Roster must have exactly 1 active windows_primary matching active_primary_slot_id and primary_term"
            )
        }
        self.format = format
        self.vaultId = vid
        self.protocolVersion = protocolVersion
        self.schemaVersion = schemaVersion
        self.registeredTablesHash = try validateSha256(registeredTablesHash, code: "INVALID_ROSTER")
        self.rosterGeneration = rosterGeneration
        self.primaryTerm = primaryTerm
        self.activePrimarySlotId = ap
        self.devices = devices
        self.handoverAuth = handoverAuth
    }

    public var isV3: Bool { format == S3CryptoConstants.rosterFormatV3 }

    public func deviceBySlot(_ slotId: String) -> RosterDeviceEntry? {
        devices.first { $0.slotId == slotId }
    }

    public func toCanonicalBytes() throws -> Data {
        let sorted = devices.sorted { utf8LessThan($0.slotId, $1.slotId) }
        let obj: JSONValue = .object([
            (key: "active_primary_slot_id", value: .string(activePrimarySlotId)),
            (key: "devices", value: .array(sorted.map { $0.toJSONValue() })),
            (key: "format", value: .string(format)),
            (key: "handover_auth", value: handoverAuth?.toJSONValue() ?? .null),
            (key: "prev_roster_digest", value: prevRosterDigest.map { .string($0) } ?? .null),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "roster_generation", value: .int(rosterGeneration)),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> DeviceRoster {
        let obj = try parseStrictControlJSON(data)
        try requireObjectFields(
            obj,
            expected: [
                "format", "vault_id", "protocol_version", "schema_version",
                "registered_tables_hash", "roster_generation", "prev_roster_digest",
                "primary_term", "active_primary_slot_id", "devices", "handover_auth",
            ],
            code: "INVALID_ROSTER"
        )
        let fmt = try requireJSONString(obj, "format", code: "INVALID_ROSTER")
        guard fmt == S3CryptoConstants.rosterFormatV2 || fmt == S3CryptoConstants.rosterFormatV3 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Unsupported roster format '\(fmt)'")
        }
        let entryFmt: RosterEntryFormat = (fmt == S3CryptoConstants.rosterFormatV3) ? .v3 : .v2
        guard case .array(let rawDevs) = obj["devices"] else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "devices must be an array")
        }
        var parsedDevs: [RosterDeviceEntry] = []
        for item in rawDevs {
            guard case .object(let dObj) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "device entry must be object")
            }
            parsedDevs.append(try RosterDeviceEntry.fromStrictObject(dObj, entryFormat: entryFmt))
        }
        let hoObj = try requireJSONOptionalObject(obj, "handover_auth", code: "INVALID_ROSTER")
        return try DeviceRoster(
            format: fmt,
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_ROSTER"),
            protocolVersion: try requireJSONInt(obj, "protocol_version", code: "INVALID_ROSTER"),
            schemaVersion: try requireJSONInt(obj, "schema_version", code: "INVALID_ROSTER"),
            registeredTablesHash: try requireJSONString(obj, "registered_tables_hash", code: "INVALID_ROSTER"),
            rosterGeneration: try requireJSONInt(obj, "roster_generation", code: "INVALID_ROSTER"),
            prevRosterDigest: try requireJSONOptionalString(obj, "prev_roster_digest", code: "INVALID_ROSTER"),
            primaryTerm: try requireJSONInt(obj, "primary_term", code: "INVALID_ROSTER"),
            activePrimarySlotId: try requireJSONString(obj, "active_primary_slot_id", code: "INVALID_ROSTER"),
            devices: parsedDevs,
            handoverAuth: try hoObj.map { try HandoverAuth.fromStrictObject($0) }
        )
    }
}

public struct RosterCheckpoint: Sendable, Equatable {
    public let vaultId: String
    public let rosterGeneration: Int64
    public let rosterDigest: String
    public let primaryTerm: Int64
    public let activePrimarySlotId: String
    public let verifiedRoster: DeviceRoster

    public init(
        vaultId: String,
        rosterGeneration: Int64,
        rosterDigest: String,
        primaryTerm: Int64,
        activePrimarySlotId: String,
        verifiedRoster: DeviceRoster
    ) throws {
        self.vaultId = try requireHex32(vaultId, field: "checkpoint.vault_id")
        self.rosterDigest = try validateSha256(rosterDigest, code: "INVALID_ROSTER_CHECKPOINT")
        guard verifiedRoster.vaultId == self.vaultId,
              verifiedRoster.rosterGeneration == rosterGeneration,
              verifiedRoster.primaryTerm == primaryTerm,
              verifiedRoster.activePrimarySlotId == activePrimarySlotId
        else {
            throw SyncCoreError.dataIntegrity(
                code: "INVALID_ROSTER_CHECKPOINT",
                detail: "RosterCheckpoint summary mismatches verifiedRoster"
            )
        }
        self.rosterGeneration = rosterGeneration
        self.primaryTerm = primaryTerm
        self.activePrimarySlotId = activePrimarySlotId
        self.verifiedRoster = verifiedRoster
    }
}

public struct SnapshotPartRef: Sendable, Equatable {
    public let index: Int64
    public let relKey: String
    public let plainSize: Int64
    public let plainSha256: String
    public let ciphertextSize: Int64
    public let ciphertextSha256: String

    public init(
        index: Int64,
        relKey: String,
        plainSize: Int64,
        plainSha256: String,
        ciphertextSize: Int64,
        ciphertextSha256: String
    ) throws {
        guard index >= 0, plainSize >= 0,
              ciphertextSize >= Int64(S3CryptoConstants.lpe2MinEnvelopeLen),
              ciphertextSize <= Int64(S3CryptoConstants.lpe2MaxEnvelopeLen)
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "SnapshotPartRef sizes out of bounds")
        }
        _ = try validateS3RelKey(relKey)
        self.index = index
        self.relKey = relKey
        self.plainSize = plainSize
        self.plainSha256 = try validateSha256(plainSha256, code: "INVALID_SNAPSHOT_META")
        self.ciphertextSize = ciphertextSize
        self.ciphertextSha256 = try validateSha256(ciphertextSha256, code: "INVALID_SNAPSHOT_META")
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "ciphertext_sha256", value: .string(ciphertextSha256)),
            (key: "ciphertext_size", value: .int(ciphertextSize)),
            (key: "index", value: .int(index)),
            (key: "plain_sha256", value: .string(plainSha256)),
            (key: "plain_size", value: .int(plainSize)),
            (key: "rel_key", value: .string(relKey)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> SnapshotPartRef {
        try requireObjectFields(
            obj,
            expected: ["index", "rel_key", "plain_size", "plain_sha256", "ciphertext_size", "ciphertext_sha256"],
            code: "INVALID_SNAPSHOT_META"
        )
        return try SnapshotPartRef(
            index: try requireJSONInt(obj, "index", code: "INVALID_SNAPSHOT_META"),
            relKey: try requireJSONString(obj, "rel_key", code: "INVALID_SNAPSHOT_META"),
            plainSize: try requireJSONInt(obj, "plain_size", code: "INVALID_SNAPSHOT_META"),
            plainSha256: try requireJSONString(obj, "plain_sha256", code: "INVALID_SNAPSHOT_META"),
            ciphertextSize: try requireJSONInt(obj, "ciphertext_size", code: "INVALID_SNAPSHOT_META"),
            ciphertextSha256: try requireJSONString(obj, "ciphertext_sha256", code: "INVALID_SNAPSHOT_META")
        )
    }
}

public struct SnapshotLatestPointer: Sendable, Equatable {
    public let vaultId: String
    public let protocolVersion: Int64
    public let schemaVersion: Int64
    public let registeredTablesHash: String
    public let primaryTerm: Int64
    public let snapshotId: String
    public let metaDigest: String

    public init(
        vaultId: String,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        primaryTerm: Int64,
        snapshotId: String,
        metaDigest: String
    ) throws {
        self.vaultId = try requireHex32(vaultId, field: "latest.vault_id")
        guard primaryTerm >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_LATEST", detail: "primary_term must be >= 1")
        }
        self.protocolVersion = protocolVersion
        self.schemaVersion = schemaVersion
        self.registeredTablesHash = try validateSha256(registeredTablesHash, code: "INVALID_SNAPSHOT_LATEST")
        self.primaryTerm = primaryTerm
        self.snapshotId = try requireIdentifier(snapshotId, label: "latest.snapshot_id")
        self.metaDigest = try validateSha256(metaDigest, code: "INVALID_SNAPSHOT_LATEST")
    }

    public func toCanonicalBytes() throws -> Data {
        let obj: JSONValue = .object([
            (key: "meta_digest", value: .string(metaDigest)),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "snapshot_id", value: .string(snapshotId)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> SnapshotLatestPointer {
        let obj = try parseStrictControlJSON(data)
        try requireObjectFields(
            obj,
            expected: [
                "vault_id", "protocol_version", "schema_version", "registered_tables_hash",
                "primary_term", "snapshot_id", "meta_digest",
            ],
            code: "INVALID_SNAPSHOT_LATEST"
        )
        return try SnapshotLatestPointer(
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_SNAPSHOT_LATEST"),
            protocolVersion: try requireJSONInt(obj, "protocol_version", code: "INVALID_SNAPSHOT_LATEST"),
            schemaVersion: try requireJSONInt(obj, "schema_version", code: "INVALID_SNAPSHOT_LATEST"),
            registeredTablesHash: try requireJSONString(obj, "registered_tables_hash", code: "INVALID_SNAPSHOT_LATEST"),
            primaryTerm: try requireJSONInt(obj, "primary_term", code: "INVALID_SNAPSHOT_LATEST"),
            snapshotId: try requireJSONString(obj, "snapshot_id", code: "INVALID_SNAPSHOT_LATEST"),
            metaDigest: try requireJSONString(obj, "meta_digest", code: "INVALID_SNAPSHOT_LATEST")
        )
    }
}

public enum SnapshotCoveredHeadKind: String, Sendable, Codable, Equatable {
    case none
    case manifest
    case finalCheckpoint = "final_checkpoint"
}

public struct SnapshotCoveredCheckpoint: Sendable, Equatable {
    public let slotId: String
    public let instanceId: String
    public let role: SyncRole
    public let headKind: SnapshotCoveredHeadKind
    public let manifestGeneration: Int64
    public let manifestDigest: String?
    public let throughSeq: Int64
    public let commitId: String?
    public let commitDigest: String?
    public let deviceName: String?
    public let proofKind: FrozenHeadProofKind?

    public init(
        slotId: String,
        instanceId: String,
        role: SyncRole,
        headKind: SnapshotCoveredHeadKind,
        manifestGeneration: Int64,
        manifestDigest: String?,
        throughSeq: Int64,
        commitId: String?,
        commitDigest: String?,
        deviceName: String? = nil,
        proofKind: FrozenHeadProofKind? = nil
    ) throws {
        self.slotId = try requireHex32(slotId, field: "covered.slot_id")
        self.instanceId = try requireIdentifier(instanceId, label: "covered.instance_id")
        self.role = role
        self.headKind = headKind
        guard manifestGeneration >= 0 && throughSeq >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "Negative gen/seq in covered checkpoint")
        }
        if throughSeq == 0 {
            guard commitId == nil && commitDigest == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "seq=0 covered checkpoint must have nil commit")
            }
            self.commitId = nil
            self.commitDigest = nil
        } else {
            guard let cid = commitId, let cdig = commitDigest else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "seq>=1 covered checkpoint requires commit")
            }
            self.commitId = try requireIdentifier(cid, label: "covered.commit_id")
            self.commitDigest = try validateSha256(cdig, code: "INVALID_SNAPSHOT_META")
        }
        if let dn = deviceName, dn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered.device_name must be non-empty when set")
        }
        switch headKind {
        case .none:
            guard manifestGeneration == 0 && manifestDigest == nil && throughSeq == 0 && proofKind == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered head_kind='none' invariant violated")
            }
            self.manifestDigest = nil
        case .manifest:
            guard manifestGeneration >= 1, let mdig = manifestDigest, proofKind == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered head_kind='manifest' invariant violated")
            }
            self.manifestDigest = try validateSha256(mdig, code: "INVALID_SNAPSHOT_META")
        case .finalCheckpoint:
            if manifestGeneration == 0 {
                guard manifestDigest == nil else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered final_checkpoint gen=0 must have nil digest")
                }
                self.manifestDigest = nil
            } else {
                guard let mdig = manifestDigest else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered final_checkpoint gen>=1 requires digest")
                }
                self.manifestDigest = try validateSha256(mdig, code: "INVALID_SNAPSHOT_META")
            }
        }
        self.manifestGeneration = manifestGeneration
        self.throughSeq = throughSeq
        self.deviceName = deviceName
        self.proofKind = proofKind
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "commit_digest", value: commitDigest.map { .string($0) } ?? .null),
            (key: "commit_id", value: commitId.map { .string($0) } ?? .null),
            (key: "device_name", value: deviceName.map { .string($0) } ?? .null),
            (key: "head_kind", value: .string(headKind.rawValue)),
            (key: "instance_id", value: .string(instanceId)),
            (key: "manifest_digest", value: manifestDigest.map { .string($0) } ?? .null),
            (key: "manifest_generation", value: .int(manifestGeneration)),
            (key: "proof_kind", value: proofKind.map { .string($0.rawValue) } ?? .null),
            (key: "role", value: .string(role.rawValue)),
            (key: "slot_id", value: .string(slotId)),
            (key: "through_seq", value: .int(throughSeq)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> SnapshotCoveredCheckpoint {
        try requireObjectFields(
            obj,
            expected: [
                "slot_id", "instance_id", "role", "head_kind", "manifest_generation",
                "manifest_digest", "through_seq", "commit_id", "commit_digest",
                "device_name", "proof_kind",
            ],
            code: "INVALID_SNAPSHOT_META"
        )
        let roleRaw = try requireJSONString(obj, "role", code: "INVALID_SNAPSHOT_META")
        let hkRaw = try requireJSONString(obj, "head_kind", code: "INVALID_SNAPSHOT_META")
        guard let role = SyncRole(rawValue: roleRaw), let hk = SnapshotCoveredHeadKind(rawValue: hkRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "Invalid role/head_kind in covered checkpoint")
        }
        let pkOpt = try requireJSONOptionalString(obj, "proof_kind", code: "INVALID_SNAPSHOT_META")
        let pk: FrozenHeadProofKind?
        if let pkRaw = pkOpt {
            guard let parsedPk = FrozenHeadProofKind(rawValue: pkRaw) else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "Invalid proof_kind '\(pkRaw)'")
            }
            pk = parsedPk
        } else {
            pk = nil
        }
        return try SnapshotCoveredCheckpoint(
            slotId: try requireJSONString(obj, "slot_id", code: "INVALID_SNAPSHOT_META"),
            instanceId: try requireJSONString(obj, "instance_id", code: "INVALID_SNAPSHOT_META"),
            role: role,
            headKind: hk,
            manifestGeneration: try requireJSONInt(obj, "manifest_generation", code: "INVALID_SNAPSHOT_META"),
            manifestDigest: try requireJSONOptionalString(obj, "manifest_digest", code: "INVALID_SNAPSHOT_META"),
            throughSeq: try requireJSONInt(obj, "through_seq", code: "INVALID_SNAPSHOT_META"),
            commitId: try requireJSONOptionalString(obj, "commit_id", code: "INVALID_SNAPSHOT_META"),
            commitDigest: try requireJSONOptionalString(obj, "commit_digest", code: "INVALID_SNAPSHOT_META"),
            deviceName: try requireJSONOptionalString(obj, "device_name", code: "INVALID_SNAPSHOT_META"),
            proofKind: pk
        )
    }
}

public struct SnapshotRequiredBlob: Sendable, Equatable, Hashable {
    public let partition: String
    public let sha256: String
    public let sizeBytes: Int64

    public init(partition: String, sha256: String, sizeBytes: Int64) throws {
        guard partition == "media" || partition == "session_snapshot" else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "Invalid snapshot blob partition '\(partition)'")
        }
        guard sizeBytes >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "snapshot blob size_bytes must be >= 0")
        }
        self.partition = partition
        self.sha256 = try validateSha256(sha256, code: "INVALID_SNAPSHOT_PART")
        self.sizeBytes = sizeBytes
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "partition", value: .string(partition)),
            (key: "sha256", value: .string(sha256)),
            (key: "size_bytes", value: .int(sizeBytes)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> SnapshotRequiredBlob {
        try requireObjectFields(obj, expected: ["partition", "sha256", "size_bytes"], code: "INVALID_SNAPSHOT_PART")
        return try SnapshotRequiredBlob(
            partition: try requireJSONString(obj, "partition", code: "INVALID_SNAPSHOT_PART"),
            sha256: try requireJSONString(obj, "sha256", code: "INVALID_SNAPSHOT_PART"),
            sizeBytes: try requireJSONInt(obj, "size_bytes", code: "INVALID_SNAPSHOT_PART")
        )
    }
}

public func computeSnapshotRequiredBlobsDigest(_ blobs: [SnapshotRequiredBlob]) throws -> String {
    let ordered = blobs.sorted { lhs, rhs in
        if lhs.partition != rhs.partition { return utf8LessThan(lhs.partition, rhs.partition) }
        return utf8LessThan(lhs.sha256, rhs.sha256)
    }
    return sha256Hex(try CanonicalJSON.encodeValue(.array(ordered.map { $0.toJSONValue() })))
}

public struct SnapshotMeta: Sendable, Equatable {
    public static let defaultCreatedAt = "2000-01-01T00:00:00.000000Z"
    public static let defaultInstanceId = "win#000000000000"
    public static let defaultZeroSha = String(repeating: "0", count: 64)
    public static let defaultEmptyBlobsDigest = "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"

    public let format: String
    public let vaultId: String
    public let protocolVersion: Int64
    public let schemaVersion: Int64
    public let registeredTables: [String]
    public let registeredTablesHash: String
    public let primaryTerm: Int64
    public let snapshotId: String
    public let createdAt: String
    public let createdBySlotId: String
    public let createdByInstanceId: String
    public let rosterGeneration: Int64
    public let rosterDigest: String
    public let prevSnapshotRef: SnapshotAuthorizedRef?
    public let coveredCheckpoints: [SnapshotCoveredCheckpoint]
    public let requiredBlobsDigest: String
    public let requiredBlobCount: Int64
    public let totalRowCount: Int64
    public let acceptedMobileTypeCreationsCount: Int64
    public let partCount: Int64
    public let parts: [SnapshotPartRef]

    public init(
        vaultId: String,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        primaryTerm: Int64,
        snapshotId: String,
        partCount: Int64,
        parts: [SnapshotPartRef],
        format: String = S3CryptoConstants.snapshotMetaFormat,
        registeredTables: [String] = [],
        createdAt: String = SnapshotMeta.defaultCreatedAt,
        createdBySlotId: String = S3CryptoConstants.lpe2AdminSlotHex,
        createdByInstanceId: String = SnapshotMeta.defaultInstanceId,
        rosterGeneration: Int64 = 1,
        rosterDigest: String = SnapshotMeta.defaultZeroSha,
        prevSnapshotRef: SnapshotAuthorizedRef? = nil,
        coveredCheckpoints: [SnapshotCoveredCheckpoint] = [],
        requiredBlobsDigest: String = SnapshotMeta.defaultEmptyBlobsDigest,
        requiredBlobCount: Int64 = 0,
        totalRowCount: Int64 = 0,
        acceptedMobileTypeCreationsCount: Int64 = 0
    ) throws {
        guard format == S3CryptoConstants.snapshotMetaFormat else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "Unsupported SnapshotMeta format '\(format)'")
        }
        self.format = format
        self.vaultId = try requireHex32(vaultId, field: "meta.vault_id")
        self.protocolVersion = protocolVersion
        self.schemaVersion = schemaVersion
        self.registeredTablesHash = try validateSha256(registeredTablesHash, code: "INVALID_SNAPSHOT_META")
        if !registeredTables.isEmpty {
            let expectedHash = sha256Hex(try computeRegisteredTablesHashInput(registeredTables))
            guard expectedHash == self.registeredTablesHash else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "registered_tables mismatches registered_tables_hash")
            }
            guard registeredTables == registeredTables.sorted(by: utf8LessThan) else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "registered_tables must be canonically sorted")
            }
        }
        self.registeredTables = registeredTables
        guard primaryTerm >= 1, partCount >= 1, partCount <= S3CryptoConstants.snapshotMaxParts, Int64(parts.count) == partCount else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "SnapshotMeta primaryTerm/partCount invalid")
        }
        self.primaryTerm = primaryTerm
        self.snapshotId = try requireIdentifier(snapshotId, label: "meta.snapshot_id")
        _ = try parseUtcMicros(createdAt)
        self.createdAt = createdAt
        if createdBySlotId != S3CryptoConstants.lpe2AdminSlotHex {
            _ = try requireHex32(createdBySlotId, field: "meta.created_by_slot_id")
        }
        self.createdBySlotId = createdBySlotId
        self.createdByInstanceId = try requireIdentifier(createdByInstanceId, label: "meta.created_by_instance_id")
        guard rosterGeneration >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "roster_generation must be >= 1")
        }
        self.rosterGeneration = rosterGeneration
        self.rosterDigest = try validateSha256(rosterDigest, code: "INVALID_SNAPSHOT_META")
        if let pref = prevSnapshotRef, pref.primaryTerm > primaryTerm {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "prev_snapshot_ref.primary_term > primary_term")
        }
        self.prevSnapshotRef = prevSnapshotRef
        var prevSlot: String? = nil
        for cp in coveredCheckpoints {
            if let ps = prevSlot, !utf8LessThan(ps, cp.slotId) {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered_checkpoints must be strictly sorted by unique slot_id")
            }
            prevSlot = cp.slotId
        }
        self.coveredCheckpoints = coveredCheckpoints
        self.requiredBlobsDigest = try validateSha256(requiredBlobsDigest, code: "INVALID_SNAPSHOT_META")
        guard requiredBlobCount >= 0 && totalRowCount >= 0 && acceptedMobileTypeCreationsCount >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "Snapshot counts must be >= 0")
        }
        self.requiredBlobCount = requiredBlobCount
        self.totalRowCount = totalRowCount
        self.acceptedMobileTypeCreationsCount = acceptedMobileTypeCreationsCount
        self.partCount = partCount
        var totalPlain: Int64 = 0
        for (i, part) in parts.enumerated() {
            let expectedKey = try snapshotPartRelKey(term: primaryTerm, snapshotId: self.snapshotId, index: Int64(i))
            guard part.index == Int64(i) && part.relKey == expectedKey else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "SnapshotPartRef index/rel_key mismatch at \(i)")
            }
            guard part.plainSize <= S3CryptoConstants.snapshotPartMaxPlainBytes else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "SnapshotPartRef plain_size exceeds ceiling")
            }
            totalPlain += part.plainSize
        }
        guard totalPlain <= S3CryptoConstants.snapshotMaxTotalPlainBytes else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TOO_LARGE", detail: "Snapshot total plaintext exceeds 512 MiB")
        }
        self.parts = parts
    }

    public func coveredBySlot(_ slotId: String) -> SnapshotCoveredCheckpoint? {
        coveredCheckpoints.first { $0.slotId == slotId }
    }

    public func toCanonicalBytes() throws -> Data {
        let obj: JSONValue = .object([
            (key: "accepted_mobile_type_creations_count", value: .int(acceptedMobileTypeCreationsCount)),
            (key: "covered_checkpoints", value: .array(coveredCheckpoints.map { $0.toJSONValue() })),
            (key: "created_at", value: .string(createdAt)),
            (key: "created_by_instance_id", value: .string(createdByInstanceId)),
            (key: "created_by_slot_id", value: .string(createdBySlotId)),
            (key: "format", value: .string(format)),
            (key: "part_count", value: .int(partCount)),
            (key: "parts", value: .array(parts.map { $0.toJSONValue() })),
            (key: "prev_snapshot_ref", value: prevSnapshotRef?.toJSONValue() ?? .null),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "registered_tables", value: .array(registeredTables.map { .string($0) })),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "required_blob_count", value: .int(requiredBlobCount)),
            (key: "required_blobs_digest", value: .string(requiredBlobsDigest)),
            (key: "roster_digest", value: .string(rosterDigest)),
            (key: "roster_generation", value: .int(rosterGeneration)),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "snapshot_id", value: .string(snapshotId)),
            (key: "total_row_count", value: .int(totalRowCount)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> SnapshotMeta {
        let obj = try parseStrictControlJSON(data)
        try requireObjectFields(
            obj,
            expected: [
                "format", "vault_id", "protocol_version", "schema_version",
                "registered_tables", "registered_tables_hash", "primary_term",
                "snapshot_id", "created_at", "created_by_slot_id", "created_by_instance_id",
                "roster_generation", "roster_digest", "prev_snapshot_ref",
                "covered_checkpoints", "required_blobs_digest", "required_blob_count",
                "total_row_count", "accepted_mobile_type_creations_count",
                "part_count", "parts",
            ],
            code: "INVALID_SNAPSHOT_META"
        )
        guard case .array(let rawTables) = obj["registered_tables"],
              case .array(let rawCov) = obj["covered_checkpoints"],
              case .array(let rawParts) = obj["parts"]
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "Expected arrays in SnapshotMeta")
        }
        var rtbls: [String] = []
        for item in rawTables {
            guard case .string(let s) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "registered_tables entry must be string")
            }
            rtbls.append(s)
        }
        var covs: [SnapshotCoveredCheckpoint] = []
        for item in rawCov {
            guard case .object(let cObj) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "covered_checkpoints entry must be object")
            }
            covs.append(try SnapshotCoveredCheckpoint.fromStrictObject(cObj))
        }
        var parsedParts: [SnapshotPartRef] = []
        for item in rawParts {
            guard case .object(let pObj) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_META", detail: "part entry must be object")
            }
            parsedParts.append(try SnapshotPartRef.fromStrictObject(pObj))
        }
        let prefObj = try requireJSONOptionalObject(obj, "prev_snapshot_ref", code: "INVALID_SNAPSHOT_META")
        return try SnapshotMeta(
            vaultId: try requireJSONString(obj, "vault_id", code: "INVALID_SNAPSHOT_META"),
            protocolVersion: try requireJSONInt(obj, "protocol_version", code: "INVALID_SNAPSHOT_META"),
            schemaVersion: try requireJSONInt(obj, "schema_version", code: "INVALID_SNAPSHOT_META"),
            registeredTablesHash: try requireJSONString(obj, "registered_tables_hash", code: "INVALID_SNAPSHOT_META"),
            primaryTerm: try requireJSONInt(obj, "primary_term", code: "INVALID_SNAPSHOT_META"),
            snapshotId: try requireJSONString(obj, "snapshot_id", code: "INVALID_SNAPSHOT_META"),
            partCount: try requireJSONInt(obj, "part_count", code: "INVALID_SNAPSHOT_META"),
            parts: parsedParts,
            format: try requireJSONString(obj, "format", code: "INVALID_SNAPSHOT_META"),
            registeredTables: rtbls,
            createdAt: try requireJSONString(obj, "created_at", code: "INVALID_SNAPSHOT_META"),
            createdBySlotId: try requireJSONString(obj, "created_by_slot_id", code: "INVALID_SNAPSHOT_META"),
            createdByInstanceId: try requireJSONString(obj, "created_by_instance_id", code: "INVALID_SNAPSHOT_META"),
            rosterGeneration: try requireJSONInt(obj, "roster_generation", code: "INVALID_SNAPSHOT_META"),
            rosterDigest: try requireJSONString(obj, "roster_digest", code: "INVALID_SNAPSHOT_META"),
            prevSnapshotRef: try prefObj.map { try SnapshotAuthorizedRef.fromStrictObject($0) },
            coveredCheckpoints: covs,
            requiredBlobsDigest: try requireJSONString(obj, "required_blobs_digest", code: "INVALID_SNAPSHOT_META"),
            requiredBlobCount: try requireJSONInt(obj, "required_blob_count", code: "INVALID_SNAPSHOT_META"),
            totalRowCount: try requireJSONInt(obj, "total_row_count", code: "INVALID_SNAPSHOT_META"),
            acceptedMobileTypeCreationsCount: try requireJSONInt(obj, "accepted_mobile_type_creations_count", code: "INVALID_SNAPSHOT_META")
        )
    }
}

// MARK: - S3 Storage Operation Result Models

public struct S3HeadResult: Sendable, Equatable {
    public let etag: String
    public let contentLength: Int64
    public init(etag: String, contentLength: Int64) {
        self.etag = etag
        self.contentLength = contentLength
    }
}

public struct S3PutResult: Sendable, Equatable {
    public let etag: String
    public init(etag: String) { self.etag = etag }
}

public struct S3GetResult: Sendable, Equatable {
    public let body: Data
    public let etag: String?
    public let contentLength: Int64?
    public let notModified: Bool
    public let contentRange: String?

    public init(
        body: Data = Data(),
        etag: String? = nil,
        contentLength: Int64? = nil,
        notModified: Bool = false,
        contentRange: String? = nil
    ) {
        self.body = body
        self.etag = etag
        self.contentLength = contentLength
        self.notModified = notModified
        self.contentRange = contentRange
    }
}

public struct S3ObjectSummary: Sendable, Equatable {
    public let relKey: String
    public let size: Int64
    public let etag: String
    public init(relKey: String, size: Int64, etag: String) {
        self.relKey = relKey
        self.size = size
        self.etag = etag
    }
}

public struct S3ListPage: Sendable, Equatable {
    public let objects: [S3ObjectSummary]
    public let isTruncated: Bool
    public let nextContinuationToken: String?
    public init(objects: [S3ObjectSummary], isTruncated: Bool, nextContinuationToken: String?) {
        self.objects = objects
        self.isTruncated = isTruncated
        self.nextContinuationToken = nextContinuationToken
    }
}

public struct S3UploadedPart: Sendable, Equatable {
    public let partNumber: Int
    public let etag: String
    public let size: Int64?
    public init(partNumber: Int, etag: String, size: Int64? = nil) {
        self.partNumber = partNumber
        self.etag = etag
        self.size = size
    }
}

public struct S3CapabilityReport: Sendable, Equatable, Decodable {
    public let writable: Bool
    public let readOnlyRestoreOnly: Bool
    public let putIfNoneMatchSupported: Bool
    public let concurrentCreateRaceSafe: Bool
    public let putIfMatchSupported: Bool
    public let rangeIfMatchSupported: Bool
    public let multipartIfNoneMatchSupported: Bool
    public let failedChecks: [String]
    public let detail: String

    public init(
        writable: Bool,
        readOnlyRestoreOnly: Bool,
        putIfNoneMatchSupported: Bool,
        concurrentCreateRaceSafe: Bool,
        putIfMatchSupported: Bool,
        rangeIfMatchSupported: Bool,
        multipartIfNoneMatchSupported: Bool,
        failedChecks: [String] = [],
        detail: String = ""
    ) {
        self.writable = writable
        self.readOnlyRestoreOnly = readOnlyRestoreOnly
        self.putIfNoneMatchSupported = putIfNoneMatchSupported
        self.concurrentCreateRaceSafe = concurrentCreateRaceSafe
        self.putIfMatchSupported = putIfMatchSupported
        self.rangeIfMatchSupported = rangeIfMatchSupported
        self.multipartIfNoneMatchSupported = multipartIfNoneMatchSupported
        self.failedChecks = failedChecks
        self.detail = detail
    }
}
