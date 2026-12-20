import Foundation

/// Canonical immutable Dotted Version Vector mapping sorted UTF-8 actor IDs to positive Int64 counters.
public struct VersionVector: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let actor: String
        public let seq: Int64

        public init(actor: String, seq: Int64) {
            self.actor = actor
            self.seq = seq
        }

        public static func == (lhs: Entry, rhs: Entry) -> Bool {
            utf8Equal(lhs.actor, rhs.actor) && lhs.seq == rhs.seq
        }
    }

    public let entries: [Entry]

    public static let empty = VersionVector(canonicalEntries: [])

    private init(canonicalEntries: [Entry]) {
        self.entries = canonicalEntries
    }

    public init(_ raw: [String: Int64]) throws {
        var dedup: [(String, Int64)] = []
        dedup.reserveCapacity(raw.count)
        for (actor, seq) in raw {
            _ = try requireIdentifier(actor, label: "VersionVector actor key")
            guard seq >= 0 else {
                throw SyncCoreError.validation(
                    code: "INVALID_VERSION_VECTOR",
                    detail: "VersionVector counter must be >= 0, got \(seq)"
                )
            }
            if seq > 0 {
                dedup.append((actor, seq))
            }
        }
        dedup.sort { utf8LessThan($0.0, $1.0) }
        self.entries = dedup.map { Entry(actor: $0.0, seq: $0.1) }
    }

    public init(entries rawEntries: [(String, Int64)]) throws {
        var sorted: [(String, Int64)] = []
        sorted.reserveCapacity(rawEntries.count)
        for (actor, seq) in rawEntries {
            _ = try requireIdentifier(actor, label: "VersionVector actor key")
            guard seq >= 0 else {
                throw SyncCoreError.validation(
                    code: "INVALID_VERSION_VECTOR",
                    detail: "VersionVector counter must be >= 0, got \(seq)"
                )
            }
            if seq > 0 {
                sorted.append((actor, seq))
            }
        }
        sorted.sort { utf8LessThan($0.0, $1.0) }
        var collapsed: [Entry] = []
        for (actor, seq) in sorted {
            if let last = collapsed.last, utf8Equal(last.actor, actor) {
                collapsed[collapsed.count - 1] = Entry(actor: actor, seq: max(last.seq, seq))
            } else {
                collapsed.append(Entry(actor: actor, seq: seq))
            }
        }
        self.entries = collapsed
    }

    public func counter(for actor: String) -> Int64 {
        for entry in entries where utf8Equal(entry.actor, actor) {
            return entry.seq
        }
        return 0
    }

    public func incrementing(actor: String) throws -> VersionVector {
        _ = try requireIdentifier(actor, label: "VersionVector actor key")
        let current = counter(for: actor)
        guard current < Int64.max else {
            throw SyncCoreError.validation(
                code: "INVALID_VERSION_VECTOR",
                detail: "VersionVector counter overflow for actor '\(actor)'"
            )
        }
        var pairs = entries.map { ($0.actor, $0.seq) }
        if let idx = pairs.firstIndex(where: { utf8Equal($0.0, actor) }) {
            pairs[idx] = (actor, current + 1)
        } else {
            pairs.append((actor, current + 1))
        }
        return try VersionVector(entries: pairs)
    }

    public func merging(_ other: VersionVector) -> VersionVector {
        var result: [Entry] = []
        result.reserveCapacity(entries.count + other.entries.count)
        var i = 0
        var j = 0
        while i < entries.count && j < other.entries.count {
            let cmp = utf8Compare(entries[i].actor, other.entries[j].actor)
            if cmp == 0 {
                result.append(Entry(actor: entries[i].actor, seq: max(entries[i].seq, other.entries[j].seq)))
                i += 1
                j += 1
            } else if cmp < 0 {
                result.append(entries[i])
                i += 1
            } else {
                result.append(other.entries[j])
                j += 1
            }
        }
        while i < entries.count {
            result.append(entries[i])
            i += 1
        }
        while j < other.entries.count {
            result.append(other.entries[j])
            j += 1
        }
        return VersionVector(canonicalEntries: result)
    }

    public func isLessThanOrEqual(to other: VersionVector) -> Bool {
        for entry in entries {
            if entry.seq > other.counter(for: entry.actor) {
                return false
            }
        }
        return true
    }

    public func isStrictlyLessThan(_ other: VersionVector) -> Bool {
        isLessThanOrEqual(to: other) && self != other
    }

    public func dotSeen(actor: String, seq: Int64) throws -> Bool {
        guard seq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_DVV_DOT", detail: "DVV dot_seq must be >= 0")
        }
        if actor.isEmpty {
            guard seq == 0 else {
                throw SyncCoreError.validation(
                    code: "INVALID_DVV_DOT",
                    detail: "Tombstone dot with empty actor must have seq == 0, got \(seq)"
                )
            }
            return true
        }
        _ = try requireIdentifier(actor, label: "DVV dot_actor")
        guard seq >= 1 else {
            throw SyncCoreError.validation(
                code: "INVALID_DVV_DOT",
                detail: "Active dot for actor '\(actor)' must have seq >= 1, got \(seq)"
            )
        }
        return seq <= counter(for: actor)
    }

    public func toJSONString() -> String {
        var out = "{"
        for (idx, entry) in entries.enumerated() {
            if idx > 0 { out.append(",") }
            out.append(CanonicalJSON.encodeString(entry.actor))
            out.append(":")
            out.append(String(entry.seq))
        }
        out.append("}")
        return out
    }

    public static func fromJSONString(_ raw: String) throws -> VersionVector {
        guard let data = raw.data(using: .utf8) else {
            throw SyncCoreError.validation(code: "INVALID_VERSION_VECTOR", detail: "Invalid UTF-8 version_json")
        }
        let decoded: [String: SyncScalar]
        do {
            decoded = try JSONDecoder().decode([String: SyncScalar].self, from: data)
        } catch {
            throw SyncCoreError.validation(
                code: "INVALID_VERSION_VECTOR",
                detail: "version_json must be a JSON object of string -> int: \(error)"
            )
        }
        var pairs: [(String, Int64)] = []
        pairs.reserveCapacity(decoded.count)
        for (k, v) in decoded {
            guard case .int(let seq) = v else {
                throw SyncCoreError.validation(
                    code: "INVALID_VERSION_VECTOR",
                    detail: "version_json counter for '\(k)' must be an integer"
                )
            }
            pairs.append((k, seq))
        }
        return try VersionVector(entries: pairs)
    }
}
