import Foundation

/// Flat SQLite-compatible JSON scalar carried inside `SyncRow.payload`.
public enum SyncScalar: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)

    public static func == (lhs: SyncScalar, rhs: SyncScalar) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            let na = a == 0.0 ? 0.0 : a
            let nb = b == 0.0 ? 0.0 : b
            return na.bitPattern == nb.bitPattern
        case (.string(let a), .string(let b)):
            return utf8Equal(a, b)
        default:
            return false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let b = try? container.decode(Bool.self) {
            self = .bool(b)
            return
        }
        if let i = try? container.decode(Int64.self) {
            self = .int(i)
            return
        }
        if let d = try? container.decode(Double.self) {
            guard d.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite float is forbidden in SyncScalar"
                )
            }
            self = .double(d == 0.0 ? 0.0 : d)
            return
        }
        if let s = try? container.decode(String.self) {
            self = .string(s)
            return
        }
        throw DecodingError.typeMismatch(
            SyncScalar.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "SyncScalar must be null, bool, int64, finite double, or string"
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            guard d.isFinite else {
                throw EncodingError.invalidValue(
                    d,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite float is forbidden in SyncScalar"
                    )
                )
            }
            try container.encode(d == 0.0 ? 0.0 : d)
        case .string(let s):
            try container.encode(s)
        }
    }
}

/// LifePrism Sync v1 canonical JSON serializer (UTF-8 key order + RFC 8785 Section 3.2.2.3
/// float formatting + exact signed Int64 integers), aligned byte-for-byte with Python `sync_contract.py`.
public enum CanonicalJSON {
    public static func encodeString(_ value: String) -> String {
        var out = "\""
        out.reserveCapacity(value.utf8.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00..<0x20:
                out.append(String(format: "\\u%04x", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
        return out
    }

    /// Format a finite positive IEEE-754 float64 using ECMAScript / RFC 8785 Section 3.2.2.3.
    public static func encodePositiveDouble(_ m: Double) -> String {
        let raw = String(m).lowercased()
        let mantissa: Substring
        let exp: Int
        if let eIdx = raw.firstIndex(of: "e") {
            mantissa = raw[..<eIdx]
            let expStr = raw[raw.index(after: eIdx)...]
            exp = Int(expStr) ?? 0
        } else {
            mantissa = raw[...]
            exp = 0
        }

        let intPart: Substring
        let fracPart: Substring
        if let dotIdx = mantissa.firstIndex(of: ".") {
            intPart = mantissa[..<dotIdx]
            fracPart = mantissa[mantissa.index(after: dotIdx)...]
        } else {
            intPart = mantissa
            fracPart = ""
        }

        let combined = String(intPart) + String(fracPart)
        var leadingZeros = 0
        for ch in combined {
            if ch == "0" {
                leadingZeros += 1
            } else {
                break
            }
        }
        let strippedLeft = combined.dropFirst(leadingZeros)
        var s = String(strippedLeft)
        while s.last == "0" {
            s.removeLast()
        }
        if s.isEmpty { return "0" }

        let k = s.count
        let n = intPart.count - leadingZeros + exp

        if k <= n && n <= 21 {
            return s + String(repeating: "0", count: n - k)
        }
        if 0 < n && n < k {
            let split = s.index(s.startIndex, offsetBy: n)
            return "\(s[..<split]).\(s[split...])"
        }
        if -6 < n && n <= 0 {
            return "0." + String(repeating: "0", count: -n) + s
        }
        let expVal = n - 1
        let expSign = expVal >= 0 ? "+" : "-"
        let absExp = abs(expVal)
        if k == 1 {
            return "\(s)e\(expSign)\(absExp)"
        }
        let afterFirst = s.index(after: s.startIndex)
        return "\(s[s.startIndex]).\(s[afterFirst...])e\(expSign)\(absExp)"
    }

    public static func encodeScalar(_ scalar: SyncScalar) -> String {
        switch scalar {
        case .null:
            return "null"
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            if d == 0.0 { return "0" }
            if d < 0.0 { return "-" + encodePositiveDouble(-d) }
            return encodePositiveDouble(d)
        case .string(let s):
            return encodeString(s)
        }
    }

    public static func encodeFlatObject(_ pairs: [(String, SyncScalar)]) -> String {
        let sorted = pairs.sorted { utf8LessThan($0.0, $1.0) }
        var out = "{"
        for (idx, (k, v)) in sorted.enumerated() {
            if idx > 0 { out.append(",") }
            out.append(encodeString(k))
            out.append(":")
            out.append(encodeScalar(v))
        }
        out.append("}")
        return out
    }
}

private let reservedSyncColumns: Set<String> = [
    "created_at",
    "updated_at",
    "updated_by",
    "deleted_at",
    "received_from_peer",
    "sync_seq",
]

/// Table-agnostic immutable sync row snapshot aligned 1:1 with Python `SyncRow` & `SyncRowWire`.
public struct SyncRow: Sendable, Equatable {
    public let table: String
    public let pk: String
    /// Payload entries stored sorted by UTF-8 key order (preserves exact NFC/NFD keys).
    public let payloadEntries: [(key: String, value: SyncScalar)]
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        table: String,
        pk: String,
        payload: [(String, SyncScalar)],
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.table = try requireIdentifier(table, label: "SyncRow table")
        self.pk = try requireIdentifier(pk, label: "SyncRow pk")
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "SyncRow updated_by")
        if let deletedAt = deletedAt {
            _ = try parseUtcMicros(deletedAt)
        }
        self.deletedAt = deletedAt
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "SyncRow received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "SyncRow sync_seq must be >= 0")
        }
        self.syncSeq = syncSeq

        var validated: [(key: String, value: SyncScalar)] = []
        validated.reserveCapacity(payload.count)
        for (rawKey, rawVal) in payload {
            let key = try requireIdentifier(rawKey, label: "SyncRow payload key")
            if reservedSyncColumns.contains(key) {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_ROW",
                    detail: "SyncRow payload must not duplicate reserved sync column '\(key)'"
                )
            }
            if case .double(let d) = rawVal {
                guard d.isFinite else {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_ROW",
                        detail: "SyncRow payload['\(key)'] float must be finite"
                    )
                }
                validated.append((key: key, value: .double(d == 0.0 ? 0.0 : d)))
            } else {
                validated.append((key: key, value: rawVal))
            }
        }
        validated.sort { utf8LessThan($0.key, $1.key) }
        if validated.count > 1 {
            for i in 1..<validated.count {
                if utf8Equal(validated[i - 1].key, validated[i].key) {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_ROW",
                        detail: "Duplicate payload key '\(validated[i].key)' in SyncRow"
                    )
                }
            }
        }
        self.payloadEntries = validated
    }

    public init(
        table: String,
        pk: String,
        payloadDict: [String: SyncScalar],
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        try self.init(
            table: table,
            pk: pk,
            payload: payloadDict.map { ($0.key, $0.value) },
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    public func payloadValue(for key: String) -> SyncScalar? {
        for entry in payloadEntries where utf8Equal(entry.key, key) {
            return entry.value
        }
        return nil
    }

    public var payloadKeySet: Set<String> {
        Set(payloadEntries.map { $0.key })
    }

    public func with(
        createdAt: String? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> SyncRow {
        try SyncRow(
            table: table,
            pk: pk,
            payload: payloadEntries.map { ($0.key, $0.value) },
            createdAt: createdAt ?? self.createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer ?? self.receivedFromPeer,
            syncSeq: syncSeq ?? self.syncSeq
        )
    }

    public func canonicalJSON() -> String {
        let deleted = deletedAt.map { CanonicalJSON.encodeString($0) } ?? "null"
        let payloadJSON = CanonicalJSON.encodeFlatObject(payloadEntries.map { ($0.key, $0.value) })
        return "{"
            + "\"deleted_at\":\(deleted),"
            + "\"payload\":\(payloadJSON),"
            + "\"pk\":\(CanonicalJSON.encodeString(pk)),"
            + "\"table\":\(CanonicalJSON.encodeString(table)),"
            + "\"updated_at\":\(CanonicalJSON.encodeString(updatedAt)),"
            + "\"updated_by\":\(CanonicalJSON.encodeString(updatedBy))"
            + "}"
    }

    public func canonicalHash() -> String {
        sha256Hex(canonicalJSON())
    }

    public static func == (lhs: SyncRow, rhs: SyncRow) -> Bool {
        guard utf8Equal(lhs.table, rhs.table),
              utf8Equal(lhs.pk, rhs.pk),
              utf8Equal(lhs.createdAt, rhs.createdAt),
              utf8Equal(lhs.updatedAt, rhs.updatedAt),
              utf8Equal(lhs.updatedBy, rhs.updatedBy),
              lhs.syncSeq == rhs.syncSeq,
              lhs.payloadEntries.count == rhs.payloadEntries.count
        else { return false }

        switch (lhs.deletedAt, rhs.deletedAt) {
        case (nil, nil): break
        case (let a?, let b?) where utf8Equal(a, b): break
        default: return false
        }
        switch (lhs.receivedFromPeer, rhs.receivedFromPeer) {
        case (nil, nil): break
        case (let a?, let b?) where utf8Equal(a, b): break
        default: return false
        }
        for i in 0..<lhs.payloadEntries.count {
            if !utf8Equal(lhs.payloadEntries[i].key, rhs.payloadEntries[i].key)
                || lhs.payloadEntries[i].value != rhs.payloadEntries[i].value
            {
                return false
            }
        }
        return true
    }
}

// MARK: - Strict Total-Order LWW Rank & Symmetric Semilattice Merge

public enum LwwRankAtom: Sendable, Equatable, Comparable {
    case bool(Bool)
    case int(Int64)
    case string(String)

    public static func == (lhs: LwwRankAtom, rhs: LwwRankAtom) -> Bool {
        switch (lhs, rhs) {
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.string(let a), .string(let b)): return utf8Equal(a, b)
        default: return false
        }
    }

    public static func < (lhs: LwwRankAtom, rhs: LwwRankAtom) -> Bool {
        switch (lhs, rhs) {
        case (.bool(let a), .bool(let b)): return (!a && b)
        case (.int(let a), .int(let b)): return a < b
        case (.string(let a), .string(let b)): return utf8LessThan(a, b)
        default:
            return tagOrder(lhs) < tagOrder(rhs)
        }
    }

    private static func tagOrder(_ v: LwwRankAtom) -> Int {
        switch v {
        case .bool: return 0
        case .int: return 1
        case .string: return 2
        }
    }
}

public typealias LwwExtraRankFn = @Sendable (SyncRow) -> [LwwRankAtom]

public struct LwwRank: Sendable, Equatable, Comparable {
    public let updatedAt: String
    public let isDeleted: Bool
    public let extra: [LwwRankAtom]
    public let updatedBy: String
    public let canonicalHash: String
    public let canonicalJSON: String

    public static func == (lhs: LwwRank, rhs: LwwRank) -> Bool {
        utf8Equal(lhs.updatedAt, rhs.updatedAt)
            && lhs.isDeleted == rhs.isDeleted
            && lhs.extra == rhs.extra
            && utf8Equal(lhs.updatedBy, rhs.updatedBy)
            && utf8Equal(lhs.canonicalHash, rhs.canonicalHash)
            && utf8Equal(lhs.canonicalJSON, rhs.canonicalJSON)
    }

    public static func < (lhs: LwwRank, rhs: LwwRank) -> Bool {
        let c0 = utf8Compare(lhs.updatedAt, rhs.updatedAt)
        if c0 != 0 { return c0 < 0 }
        if lhs.isDeleted != rhs.isDeleted { return !lhs.isDeleted && rhs.isDeleted }
        let minLen = min(lhs.extra.count, rhs.extra.count)
        for i in 0..<minLen {
            if lhs.extra[i] != rhs.extra[i] {
                return lhs.extra[i] < rhs.extra[i]
            }
        }
        if lhs.extra.count != rhs.extra.count {
            return lhs.extra.count < rhs.extra.count
        }
        let c1 = utf8Compare(lhs.updatedBy, rhs.updatedBy)
        if c1 != 0 { return c1 < 0 }
        let c2 = utf8Compare(lhs.canonicalHash, rhs.canonicalHash)
        if c2 != 0 { return c2 < 0 }
        return utf8LessThan(lhs.canonicalJSON, rhs.canonicalJSON)
    }
}

public func lwwRank(_ row: SyncRow, extraRank: LwwExtraRankFn? = nil) -> LwwRank {
    let canon = row.canonicalJSON()
    return LwwRank(
        updatedAt: row.updatedAt,
        isDeleted: row.isDeleted,
        extra: extraRank?(row) ?? [],
        updatedBy: row.updatedBy,
        canonicalHash: sha256Hex(canon),
        canonicalJSON: canon
    )
}

public func mergeLwwRow(
    local: SyncRow?,
    remote: SyncRow,
    peerInstanceId: String,
    extraRank: LwwExtraRankFn? = nil
) throws -> (row: SyncRow, changed: Bool) {
    guard let local = local else {
        return (try remote.with(receivedFromPeer: .some(peerInstanceId)), true)
    }
    guard utf8Equal(local.table, remote.table), utf8Equal(local.pk, remote.pk) else {
        throw SyncCoreError.validation(
            code: "MISMATCHED_SYNC_ROW",
            detail: "Cannot merge mismatched SyncRows (\(local.table), \(local.pk)) vs (\(remote.table), \(remote.pk))"
        )
    }

    let created = utf8Compare(local.createdAt, remote.createdAt) <= 0 ? local.createdAt : remote.createdAt
    if utf8Equal(local.canonicalJSON(), remote.canonicalJSON()) {
        if !utf8Equal(created, local.createdAt) {
            return (try local.with(createdAt: created, receivedFromPeer: .some(peerInstanceId)), true)
        }
        return (local, false)
    }

    if lwwRank(remote, extraRank: extraRank) <= lwwRank(local, extraRank: extraRank) {
        if !utf8Equal(created, local.createdAt) {
            return (try local.with(createdAt: created, receivedFromPeer: .some(nil)), true)
        }
        return (local, false)
    }

    let origin: String? = utf8Equal(created, remote.createdAt) ? peerInstanceId : nil
    return (try remote.with(createdAt: created, receivedFromPeer: .some(origin)), true)
}
