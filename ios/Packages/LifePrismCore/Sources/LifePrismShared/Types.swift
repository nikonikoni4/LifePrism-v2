import CryptoKit
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum SyncProtocolConstants {
    public static let protocolVersion: Int64 = 3
    public static let protocolHeaderName: String = "X-LifePrism-Sync-Protocol"
    public static let lanSessionHeaderName: String = "X-LifePrism-Sync-Session"
    public static let lanLeaseGenHeaderName: String = "X-LifePrism-Sync-Lease-Gen"
    public static let defaultLanSessionTtlSeconds: Double = 60.0
    public static let minLanSessionTtlSeconds: Double = 5.0
    public static let maxLanSessionTtlSeconds: Double = 300.0
    public static let defaultLanSessionHeartbeatIntervalSeconds: Double = 20.0
    public static let mdnsServiceType: String = "_lifeprism-sync._tcp"
    public static let mdnsServiceTypeFQDN: String = "_lifeprism-sync._tcp.local."
    public static let maxSyncRounds: Int = 16
    public static let defaultMaxClockSkewSeconds: Int64 = 15 * 60
    public static let defaultMaxBlobBytes: Int64 = 512 * 1024 * 1024
    public static let defaultBlobChunkBytes: Int = 1024 * 1024
    public static let maxBlobChunkBytes: Int = 4 * 1024 * 1024
    /// Target changes page soft byte budget (leaves ample headroom under the 16 MiB hard wire ceiling).
    public static let defaultChangesPageBytes: Int = 8 * 1024 * 1024
    public static let minChangesPageBytes: Int = 64 * 1024
    public static let maxChangesPageBytes: Int = 8 * 1024 * 1024
    public static let defaultPushBatchMaxBytes: Int = defaultChangesPageBytes
    public static let maxChangesPayloadBytes: Int = 16 * 1024 * 1024
    /// Record rows reserve room for the enclosing page, table map and tombstone metadata.
    public static let maxCustomRecordWireBytes: Int = maxChangesPayloadBytes - 64 * 1024
    public static let syncWireMetadataReserveBytes: Int = 512
    public static let maxJsonResponseBytes: Int = maxChangesPayloadBytes
    public static let maxPullPagesPerRound: Int = 256
    public static let maxPushPagesPerRound: Int = 256
    public static let maxDevicePrefixLength: Int = 32

    /// Shared deterministic preset seeding constants matching `contracts/fixtures/presets_v1.json`.
    public static let seedTimestamp: String = "2000-01-01T00:00:00.000000Z"
    public static let seedActor: String = "seed#000000000000"
}

public enum SyncStopReason: String, Sendable, Equatable {
    case converged = "converged"
    case pullPageLimit = "pull_page_limit"
    case pushPageLimit = "push_page_limit"
    case roundLimit = "round_limit"
}

// MARK: - Strict UTF-8 Byte-Order String Comparisons (Never fold NFC/NFD!)

@inlinable
public func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.elementsEqual(rhs.utf8)
}

@inlinable
public func utf8LessThan(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
}

@inlinable
public func utf8Compare(_ lhs: String, _ rhs: String) -> Int {
    if utf8Equal(lhs, rhs) { return 0 }
    return utf8LessThan(lhs, rhs) ? -1 : 1
}

@inlinable
public func optionalUtf8Equal(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case (let a?, let b?): return utf8Equal(a, b)
    default: return false
    }
}

public func constantTimeUTF8Equal(_ lhs: String, _ rhs: String) -> Bool {
    let a = Array(lhs.utf8)
    let b = Array(rhs.utf8)
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<a.count {
        diff |= a[i] ^ b[i]
    }
    return diff == 0
}

// MARK: - SHA-256, Identifiers & Canonical Helpers

public func sha256Hex(_ data: Data) -> String {
    let digest = SHA256.hash(data: data)
    var out = String()
    out.reserveCapacity(64)
    for byte in digest {
        let hi = byte >> 4
        let lo = byte & 0x0F
        out.append(hexChar(hi))
        out.append(hexChar(lo))
    }
    return out
}

public func sha256Hex(_ text: String) -> String {
    sha256Hex(Data(text.utf8))
}

public func streamingSha256Hex(fileURL: URL) throws -> String {
    let fh = try FileHandle(forReadingFrom: fileURL)
    defer { try? fh.close() }
    var hasher = SHA256()
    while let chunk = try fh.read(upToCount: 262_144), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    let digest = hasher.finalize()
    var out = String()
    out.reserveCapacity(64)
    for byte in digest {
        out.append(hexChar(byte >> 4))
        out.append(hexChar(byte & 0x0F))
    }
    return out
}

@inline(__always)
private func hexChar(_ nibble: UInt8) -> Character {
    if nibble < 10 {
        return Character(UnicodeScalar(48 + nibble))
    }
    return Character(UnicodeScalar(87 + nibble))
}

public func validateSha256(_ raw: String, code: String = "INVALID_SHA256") throws -> String {
    let bytes = Array(raw.utf8)
    guard bytes.count == 64 else {
        throw SyncCoreError.validation(code: code, detail: "Invalid SHA-256 hex length: \(bytes.count)")
    }
    for b in bytes {
        let isDigit = b >= 48 && b <= 57
        let isLowerHex = b >= 97 && b <= 102
        if !isDigit && !isLowerHex {
            throw SyncCoreError.validation(code: code, detail: "Invalid SHA-256 hex character in '\(raw)'")
        }
    }
    return raw
}

/// Validates a canonical 36-character lowercase UUID string (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`).
public func validateCanonicalLowercaseUUID(_ raw: String, code: String = "INVALID_UUID") throws -> String {
    let bytes = Array(raw.utf8)
    guard bytes.count == 36,
          bytes[8] == 45, bytes[13] == 45, bytes[18] == 45, bytes[23] == 45
    else {
        throw SyncCoreError.validation(code: code, detail: "Invalid canonical lowercase UUID '\(raw)'")
    }
    for (idx, b) in bytes.enumerated() {
        if idx == 8 || idx == 13 || idx == 18 || idx == 23 { continue }
        let isDigit = b >= 48 && b <= 57
        let isLowerHex = b >= 97 && b <= 102
        if !isDigit && !isLowerHex {
            throw SyncCoreError.validation(code: code, detail: "Invalid canonical lowercase UUID '\(raw)'")
        }
    }
    return raw
}

/// Validates an RFC 9562 UUIDv7 supplied for a newly created mobile entity.
/// Historical rows may contain other identifiers and are validated by their existing row model.
public func validateCanonicalUUIDv7(_ raw: String, code: String = "INVALID_UUID_V7") throws -> String {
    let checked = try validateCanonicalLowercaseUUID(raw, code: code)
    let bytes = Array(checked.utf8)
    guard bytes[14] == 55,
          bytes[19] == 56 || bytes[19] == 57 || bytes[19] == 97 || bytes[19] == 98
    else {
        throw SyncCoreError.validation(code: code, detail: "Expected a canonical lowercase UUIDv7")
    }
    return checked
}

public func requireIdentifier(_ value: String, label: String) throws -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, utf8Equal(value, trimmed) else {
        throw SyncCoreError.validation(
            code: "INVALID_IDENTIFIER",
            detail: "\(label) must be non-empty without leading or trailing whitespace"
        )
    }
    return value
}

public func requireAsciiDevicePrefix(_ value: String, label: String = "device_prefix") throws -> String {
    let bytes = Array(value.utf8)
    guard !bytes.isEmpty, bytes.count <= SyncProtocolConstants.maxDevicePrefixLength else {
        throw SyncCoreError.validation(
            code: "INVALID_DEVICE_PREFIX",
            detail: "\(label) must be 1..\(SyncProtocolConstants.maxDevicePrefixLength) printable ASCII bytes"
        )
    }
    for b in bytes {
        if b < 33 || b > 126 || b == 35 /* '#' */ {
            throw SyncCoreError.validation(
                code: "INVALID_DEVICE_PREFIX",
                detail: "\(label) must be printable ASCII without whitespace or '#'"
            )
        }
    }
    return value
}

public func isValidHexColor(_ raw: String, requireLowercase: Bool = false) -> Bool {
    let bytes = Array(raw.utf8)
    guard bytes.count == 7, bytes[0] == 35 /* '#' */ else { return false }
    for b in bytes[1...] {
        let isDigit = b >= 48 && b <= 57
        let isLower = b >= 97 && b <= 102
        let isUpper = b >= 65 && b <= 70
        if requireLowercase {
            if !isDigit && !isLower { return false }
        } else {
            if !isDigit && !isLower && !isUpper { return false }
        }
    }
    return true
}

public func normalizeLF(_ text: String) -> String {
    // Normalize CRLF and lone CR to LF without touching NFC/NFD composition.
    let bytes = Array(text.utf8)
    var hasCR = false
    for b in bytes where b == 13 {
        hasCR = true
        break
    }
    if !hasCR { return text }

    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
        if bytes[i] == 13 {
            out.append(10)
            if i + 1 < bytes.count && bytes[i + 1] == 10 {
                i += 2
            } else {
                i += 1
            }
        } else {
            out.append(bytes[i])
            i += 1
        }
    }
    return String(decoding: out, as: UTF8.self)
}

// MARK: - Strict Calendar Date (YYYY-MM-DD) & Microsecond UTC Timestamp (Pure Int64 Arithmetic)

private func isLeapYear(_ year: Int) -> Bool {
    (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
}

private func daysInMonth(year: Int, month: Int) -> Int {
    switch month {
    case 1, 3, 5, 7, 8, 10, 12: return 31
    case 4, 6, 9, 11: return 30
    case 2: return isLeapYear(year) ? 29 : 28
    default: return 0
    }
}

/// Howard Hinnant's civil-to-days algorithm (days since 1970-01-01, exact for all Gregorian dates).
private func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
    let y = Int64(year - (month <= 2 ? 1 : 0))
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let m = Int64(month)
    let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
}

/// Howard Hinnant's days-to-civil algorithm (inverse of `daysFromCivil`).
private func civilFromDays(_ zInput: Int64) -> (year: Int, month: Int, day: Int) {
    let z = zInput + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = z - era * 146_097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp + (mp < 10 ? 3 : -9)
    let year = y + (m <= 2 ? 1 : 0)
    return (Int(year), Int(m), Int(d))
}

private func parseAsciiDigits(_ bytes: [UInt8], start: Int, count: Int) -> Int? {
    var acc = 0
    for i in start..<(start + count) {
        let b = bytes[i]
        guard b >= 48 && b <= 57 else { return nil }
        acc = acc * 10 + Int(b - 48)
    }
    return acc
}

public func validateLocalDate(_ raw: String) throws -> String {
    let bytes = Array(raw.utf8)
    guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
          let year = parseAsciiDigits(bytes, start: 0, count: 4),
          let month = parseAsciiDigits(bytes, start: 5, count: 2),
          let day = parseAsciiDigits(bytes, start: 8, count: 2),
          year >= 1 && year <= 9999,
          month >= 1 && month <= 12,
          day >= 1 && day <= daysInMonth(year: year, month: month)
    else {
        throw SyncCoreError.validation(
            code: "INVALID_LOCAL_DATE",
            detail: "Expected YYYY-MM-DD local date, got '\(raw)'"
        )
    }
    return raw
}

public func todayLocalDateString(
    date: Date = Date(),
    timeZone: TimeZone = .autoupdatingCurrent
) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let comps = cal.dateComponents([.year, .month, .day], from: date)
    let y = comps.year ?? 1970
    let m = comps.month ?? 1
    let d = comps.day ?? 1
    return String(format: "%04d-%02d-%02d", y, m, d)
}

/// Computes half-open canonical UTC range `[startUtc, endUtc)` covering one local civil calendar day `YYYY-MM-DD`.
public func localDayUtcBounds(
    dateString: String,
    timeZone: TimeZone = .autoupdatingCurrent
) throws -> (startUtc: String, endUtc: String) {
    let checked = try validateLocalDate(dateString)
    let bytes = Array(checked.utf8)
    let year = parseAsciiDigits(bytes, start: 0, count: 4) ?? 1970
    let month = parseAsciiDigits(bytes, start: 5, count: 2) ?? 1
    let day = parseAsciiDigits(bytes, start: 8, count: 2) ?? 1
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    var comps = DateComponents()
    comps.year = year
    comps.month = month
    comps.day = day
    comps.hour = 0
    comps.minute = 0
    comps.second = 0
    guard let startDate = cal.date(from: comps),
          let endDate = cal.date(byAdding: .day, value: 1, to: startDate)
    else {
        throw SyncCoreError.validation(code: "INVALID_LOCAL_DATE", detail: "Cannot resolve local day bounds for '\(dateString)'")
    }
    let startUs = Int64((startDate.timeIntervalSince1970 * 1_000_000.0).rounded())
    let endUs = Int64((endDate.timeIntervalSince1970 * 1_000_000.0).rounded())
    return (formatUtcMicros(startUs), formatUtcMicros(endUs))
}

public func parseUtcMicros(_ raw: String) throws -> Int64 {
    // Exact 27-byte format: YYYY-MM-DDTHH:MM:SS.ffffffZ
    let bytes = Array(raw.utf8)
    guard bytes.count == 27,
          bytes[4] == 45, bytes[7] == 45,
          bytes[10] == 84, // 'T'
          bytes[13] == 58, bytes[16] == 58, // ':'
          bytes[19] == 46, // '.'
          bytes[26] == 90, // 'Z'
          let year = parseAsciiDigits(bytes, start: 0, count: 4),
          let month = parseAsciiDigits(bytes, start: 5, count: 2),
          let day = parseAsciiDigits(bytes, start: 8, count: 2),
          let hour = parseAsciiDigits(bytes, start: 11, count: 2),
          let minute = parseAsciiDigits(bytes, start: 14, count: 2),
          let second = parseAsciiDigits(bytes, start: 17, count: 2),
          let micro = parseAsciiDigits(bytes, start: 20, count: 6),
          year >= 1 && year <= 9999,
          month >= 1 && month <= 12,
          day >= 1 && day <= daysInMonth(year: year, month: month),
          hour >= 0 && hour <= 23,
          minute >= 0 && minute <= 59,
          second >= 0 && second <= 59,
          micro >= 0 && micro <= 999_999
    else {
        throw SyncCoreError.validation(
            code: "INVALID_UTC_TIMESTAMP",
            detail: "Expected canonical UTC timestamp YYYY-MM-DDTHH:MM:SS.ffffffZ, got '\(raw)'"
        )
    }
    let days = daysFromCivil(year: year, month: month, day: day)
    let secs = days * 86_400 + Int64(hour) * 3_600 + Int64(minute) * 60 + Int64(second)
    return secs * 1_000_000 + Int64(micro)
}

public func formatUtcMicros(_ epochUs: Int64) -> String {
    let microsPerDay: Int64 = 86_400 * 1_000_000
    var days = epochUs / microsPerDay
    var rem = epochUs % microsPerDay
    if rem < 0 {
        rem += microsPerDay
        days -= 1
    }
    let totalSeconds = rem / 1_000_000
    let micro = Int(rem % 1_000_000)
    let hour = Int(totalSeconds / 3_600)
    let minute = Int((totalSeconds % 3_600) / 60)
    let second = Int(totalSeconds % 60)
    let (year, month, day) = civilFromDays(days)
    return String(
        format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
        year, month, day, hour, minute, second, micro
    )
}

public func hlcNext(nowUs: Int64, prev: String?) throws -> String {
    guard let prev = prev else {
        return formatUtcMicros(nowUs)
    }
    let prevUs = try parseUtcMicros(prev)
    let nextUs = nowUs <= prevUs ? (prevUs + 1) : nowUs
    return formatUtcMicros(nextUs)
}

public func utcAbsDiffExceeds(_ a: String, _ b: String, maxSeconds: Int64) throws -> Bool {
    guard maxSeconds >= 0 else {
        throw SyncCoreError.validation(code: "INVALID_CLOCK_SKEW", detail: "maxSeconds must be >= 0")
    }
    let usA = try parseUtcMicros(a)
    let usB = try parseUtcMicros(b)
    let diff: UInt64 = usA >= usB ? UInt64(bitPattern: usA &- usB) : UInt64(bitPattern: usB &- usA)
    let limit = UInt64(maxSeconds) * 1_000_000
    return diff > limit
}

// MARK: - Monotonic RFC 9562 UUIDv7 Generator

public final class UUIDv7Generator: @unchecked Sendable {
    public static let shared = UUIDv7Generator()

    private let lock = NSLock()
    private var lastMs: UInt64 = 0
    private var lastSeq: UInt16 = 0

    public init() {}

    public func next() -> String {
        lock.lock()
        defer { lock.unlock() }

        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        let nowMs = UInt64(max(0, Int64(ts.tv_sec) * 1_000 + Int64(ts.tv_nsec) / 1_000_000))

        if nowMs > lastMs {
            lastMs = nowMs
            lastSeq = UInt16.random(in: 0...0x07FF)
        } else if lastSeq < 0x0FFF {
            lastSeq &+= 1
        } else {
            lastMs &+= 1
            lastSeq = 0
        }

        let tsMs = lastMs
        let randA = lastSeq
        let randB = UInt64.random(in: 0...UInt64.max) & 0x3FFF_FFFF_FFFF_FFFF

        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = UInt8((tsMs >> 40) & 0xFF)
        bytes[1] = UInt8((tsMs >> 32) & 0xFF)
        bytes[2] = UInt8((tsMs >> 24) & 0xFF)
        bytes[3] = UInt8((tsMs >> 16) & 0xFF)
        bytes[4] = UInt8((tsMs >> 8) & 0xFF)
        bytes[5] = UInt8(tsMs & 0xFF)
        bytes[6] = 0x70 | UInt8((randA >> 8) & 0x0F)
        bytes[7] = UInt8(randA & 0xFF)
        bytes[8] = 0x80 | UInt8((randB >> 56) & 0x3F)
        bytes[9] = UInt8((randB >> 48) & 0xFF)
        bytes[10] = UInt8((randB >> 40) & 0xFF)
        bytes[11] = UInt8((randB >> 32) & 0xFF)
        bytes[12] = UInt8((randB >> 24) & 0xFF)
        bytes[13] = UInt8((randB >> 16) & 0xFF)
        bytes[14] = UInt8((randB >> 8) & 0xFF)
        bytes[15] = UInt8(randB & 0xFF)

        return String(
            format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }
}

public func randomLowercaseUUIDv4() -> String {
    UUID().uuidString.lowercased()
}

public func randomShortHex12() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
}
