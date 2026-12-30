#if canImport(CoreFoundation)
import CoreFoundation
#endif
import CryptoKit
import Foundation
import LifePrismShared

public let defaultChatSessionId = "default"

public enum ChatSessionJournalError: Error, LocalizedError, Sendable {
    case invalidFormat(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let msg): return msg
        }
    }
}

public struct ChatProjectedRun: Sendable, Equatable, Identifiable {
    public var id: String { runId }
    public let runId: String
    public let retryOf: String?
    public let createdAt: String
    public let question: String
    public let reference: String?
    public let state: String
    public let answer: String
    public let error: String
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let imageIds: [String]
    public let imageScope: String

    public init(
        runId: String,
        retryOf: String?,
        createdAt: String,
        question: String,
        reference: String?,
        state: String,
        answer: String,
        error: String,
        inputTokens: Int64?,
        outputTokens: Int64?,
        imageIds: [String] = [],
        imageScope: String = ""
    ) {
        self.runId = runId
        self.retryOf = retryOf
        self.createdAt = createdAt
        self.question = question
        self.reference = reference
        self.state = state
        self.answer = answer
        self.error = error
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.imageIds = imageIds
        self.imageScope = imageScope
    }
}

public struct ChatSessionProjection: Sendable, Equatable {
    public let sessionId: String
    public let traceId: String
    public let name: String
    public let createdAt: String
    public let updatedAt: String
    public let runs: [ChatProjectedRun]
    public let nextSeq: Int64
    public let rawEventBody: Data

    public init(
        sessionId: String,
        traceId: String,
        name: String,
        createdAt: String,
        updatedAt: String,
        runs: [ChatProjectedRun],
        nextSeq: Int64,
        rawEventBody: Data
    ) {
        self.sessionId = sessionId
        self.traceId = traceId
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.runs = runs
        self.nextSeq = nextSeq
        self.rawEventBody = rawEventBody
    }
}

private let allowedChatEventTypes: Set<String> = [
    "turn/start",
    "step/start",
    "request/header",
    "user/message",
    "assistant/message",
    "text-chunk",
    "tool/call",
    "tool/result",
    "step/end",
    "turn/end",
    "llm/retry",
    "agent/grant",
    "agent/error-handle",
    "compaction/start",
    "compaction/summary",
    "compaction/end",
]

private func isValidRunId(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard !bytes.isEmpty && bytes.count <= 64 else { return false }
    return bytes.allSatisfy {
        ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 95 || $0 == 45
    }
}

private func exactInt64(_ raw: Any?) throws -> Int64? {
    guard let raw = raw, !(raw is NSNull) else { return nil }
    if let num = raw as? NSNumber {
        // Reject Swift/ObjC bridged booleans masquerading as NSNumber.
        if CFGetTypeID(num) == CFBooleanGetTypeID() {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Boolean not allowed where integer expected")
        }
        let val = num.int64Value
        guard val >= 0 && Double(val) == num.doubleValue else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid non-negative integer value")
        }
        return val
    }
    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Expected integer value")
}

private func exactInt(_ raw: Any?) throws -> Int {
    guard let v = try exactInt64(raw) else {
        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Missing integer value")
    }
    return Int(v)
}

/// Bidirectional myagent JSONL v1 parser & writer matching Windows `contexts/chat/infra/projection.py`
/// and `contracts/sync-schema.v2.json#chat_session_jsonl_v1` byte-for-byte.
public enum SessionJournal {
    public static let defaultMaxLineBytes: Int = 16 * 1024 * 1024

    private struct ProjectionState {
        var sessionId: String = defaultChatSessionId
        var traceId: String = ""
        var name: String = ""
        var createdAt: String = SyncProtocolConstants.seedTimestamp
        var updatedAt: String = SyncProtocolConstants.seedTimestamp
        var expectedSeq: Int64 = 1
        var seenRunIds = Set<String>()
        var runs: [ChatProjectedRun] = []
        var activeStart: [String: Any]? = nil
        var prompt = ""
        var answer = ""

        mutating func consumeHeader(_ line: Data) throws {
            let metaObj = try SessionJournal.parseJSONObject(line)
            guard (metaObj["type"] as? String) == "meta_data",
                  (try? exactInt(metaObj["format_version"])) == 1
            else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid meta_data header or format_version")
            }

            let extra = metaObj["extra"] as? [String: Any] ?? [:]
            let lp = extra["lifeprism"] as? [String: Any] ?? [:]
            if let verRaw = lp["version"] {
                guard (try? exactInt(verRaw)) == 1 else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Unsupported extra.lifeprism.version")
                }
            }
            let sid = (lp["session_id"] as? String) ?? defaultChatSessionId
            if !utf8Equal(sid, defaultChatSessionId) {
                _ = try validateCanonicalLowercaseUUID(sid, code: "INVALID_SESSION_JSONL")
            }
            guard let rawTraceId = metaObj["session_id"] as? String else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Missing meta_data.session_id")
            }
            let validTrace = try validateCanonicalLowercaseUUID(rawTraceId, code: "INVALID_SESSION_JSONL")
            guard let rawName = metaObj["name"] as? String else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Missing meta_data.name")
            }
            let cat = (metaObj["created_at"] as? String) ?? SyncProtocolConstants.seedTimestamp
            let uat = (metaObj["updated_at"] as? String) ?? cat
            _ = try parseUtcMicros(cat)
            _ = try parseUtcMicros(uat)

            self.sessionId = sid
            self.traceId = validTrace
            self.name = rawName
            self.createdAt = cat
            self.updatedAt = uat
        }

        mutating func consumeEvent(_ line: Data, lineNumber: Int, transcript: ChatTranscript?) throws {
            let row = try SessionJournal.parseJSONObject(line)
            guard let kind = row["type"] as? String,
                  allowedChatEventTypes.contains(kind),
                  let data = row["data"] as? [String: Any],
                  let seq = try exactInt64(row["seq"]),
                  seq == expectedSeq,
                  let ts = row["timestamp"] as? String
            else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Malformed event line #\(lineNumber)")
            }
            _ = try parseUtcMicros(ts)

            var width: Int64 = 1
            if kind == "text-chunk" {
                guard let rawSeqs = row["source_event_seqs"] as? [Any],
                      !rawSeqs.isEmpty,
                      let dtArr = data["dt"] as? [Any],
                      dtArr.count == rawSeqs.count
                else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid text-chunk seq span")
                }
                for (i, item) in rawSeqs.enumerated() {
                    guard let s = try exactInt64(item), s == expectedSeq + Int64(i) else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Non-contiguous text-chunk source_event_seqs")
                    }
                }
                width = Int64(rawSeqs.count)
            } else {
                guard let rawUuid = row["uuid"] as? String else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Missing event uuid")
                }
                _ = try validateCanonicalLowercaseUUID(rawUuid, code: "INVALID_SESSION_JSONL")
            }
            expectedSeq += width
            transcript?.consume(row, kind: kind, seq: seq, data: data)

            if kind.hasPrefix("compaction/") {
                guard activeStart == nil else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Compaction event inside open turn")
                }
                return
            }

            guard let turnNum = try exactInt64(row["turn"]), turnNum == Int64(runs.count + 1) else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Unexpected turn index at line #\(lineNumber)")
            }

            if kind == "turn/start" {
                guard activeStart == nil else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Nested turn/start")
                }
                activeStart = row
                prompt = ""
                answer = ""
                return
            }

            guard let startRow = activeStart else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Event '\(kind)' outside open turn")
            }

            if kind == "user/message" {
                guard let msg = data["message"] as? [String: Any],
                      let content = msg["content"] as? String
                else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid user/message payload")
                }
                prompt = content
            } else if kind == "assistant/message" {
                guard let msg = data["message"] as? [String: Any] else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid assistant/message payload")
                }
                if let content = msg["content"] as? String {
                    answer = content
                } else if msg["content"] == nil || msg["content"] is NSNull {
                    answer = ""
                } else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "assistant/message content must be string or null")
                }
            } else if kind == "turn/end" {
                let startData = startRow["data"] as? [String: Any] ?? [:]
                let startExtra = startData["extra"] as? [String: Any] ?? [:]
                let before = startExtra["lifeprism"] as? [String: Any] ?? [:]
                let endExtra = data["extra"] as? [String: Any] ?? [:]
                let after = endExtra["lifeprism"] as? [String: Any] ?? [:]

                guard let runId = (before["run_id"] as? String) ?? (startRow["uuid"] as? String),
                      isValidRunId(runId),
                      seenRunIds.insert(runId).inserted
                else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid or duplicate run_id")
                }
                let question: String
                if let rawQuestion = before["question"] {
                    guard let qs = rawQuestion as? String else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid turn question")
                    }
                    question = qs
                } else {
                    question = prompt
                }
                let reference: String?
                if let rawRef = before["reference"], !(rawRef is NSNull) {
                    guard let s = rawRef as? String else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid turn reference")
                    }
                    reference = s
                } else {
                    reference = nil
                }
                guard let imageIds = (before["image_ids"] ?? [String]()) as? [String],
                      let imageScope = (before["image_scope"] ?? "") as? String,
                      imageIds.count <= 4, Set(imageIds).count == imageIds.count,
                      imageIds.isEmpty == imageScope.isEmpty else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid chat image references")
                }
                for id in imageIds { _ = try validateCanonicalLowercaseUUID(id, code: "INVALID_SESSION_JSONL") }
                if !imageIds.isEmpty { _ = try validateSha256(imageScope, code: "INVALID_SESSION_JSONL") }
                let stamp = (before["created_at"] as? String) ?? (startRow["timestamp"] as? String) ?? ts
                _ = try parseUtcMicros(stamp)

                let retryOf: String?
                if let rawRetry = before["retry_of"], !(rawRetry is NSNull) {
                    guard let r = rawRetry as? String else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid retry_of")
                    }
                    retryOf = r
                } else {
                    retryOf = nil
                }
                if let retry = retryOf {
                    guard let prev = runs.last,
                          utf8Equal(prev.runId, retry),
                          prev.state != "completed",
                          prev.imageIds == imageIds, prev.imageScope == imageScope,
                          utf8Equal(prev.question, question),
                          optionalUtf8Equal(prev.reference, reference)
                    else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid retry_of lineage")
                    }
                }

                guard let reason = data["reason_type"] as? String else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Missing turn/end reason_type")
                }
                let defaultState: String
                switch reason {
                case "success": defaultState = "completed"
                case "error": defaultState = "failed"
                case "interrupted": defaultState = "interrupted"
                default:
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Unknown reason_type '\(reason)'")
                }
                let state = (after["state"] as? String) ?? defaultState
                let stateOk = (state == defaultState)
                    || (reason == "interrupted" && (state == "cancelled" || state == "failed"))
                guard stateOk else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Inconsistent turn/end state '\(state)' for reason '\(reason)'")
                }
                if state == "completed" {
                    guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Completed turn must have non-empty assistant answer")
                    }
                }
                let errorStr: String
                if let rawErr = after["error"], !(rawErr is NSNull) {
                    guard let s = rawErr as? String else {
                        throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid turn/end error string")
                    }
                    errorStr = s
                } else {
                    errorStr = ""
                }
                let inputTokens = try exactInt64(after["input_tokens"])
                let outputTokens = try exactInt64(after["output_tokens"])

                runs.append(
                    ChatProjectedRun(
                        runId: runId,
                        retryOf: retryOf,
                        createdAt: stamp,
                        question: question,
                        reference: reference,
                        state: state,
                        answer: state == "completed" ? answer : "",
                        error: errorStr,
                        inputTokens: inputTokens,
                        outputTokens: outputTokens,
                        imageIds: imageIds,
                        imageScope: imageScope
                    )
                )
                activeStart = nil
            }
        }

        func finish(requireNonEmptyRuns: Bool, rawEventBody: Data) throws -> ChatSessionProjection {
            guard activeStart == nil else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Unclosed turn in session JSONL")
            }
            if requireNonEmptyRuns {
                guard !runs.isEmpty else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Session JSONL must contain at least one completed/closed turn")
                }
            }
            return ChatSessionProjection(
                sessionId: sessionId,
                traceId: traceId,
                name: name,
                createdAt: createdAt,
                updatedAt: updatedAt,
                runs: runs,
                nextSeq: expectedSeq,
                rawEventBody: rawEventBody
            )
        }
    }

    public static func parseProjection(bytes: Data, requireNonEmptyRuns: Bool = true) throws -> ChatSessionProjection {
        try parseProjection(bytes: bytes, requireNonEmptyRuns: requireNonEmptyRuns, transcript: nil)
    }

    static func parseProjection(bytes: Data, requireNonEmptyRuns: Bool = true,
                                transcript: ChatTranscript?) throws -> ChatSessionProjection {
        guard !bytes.isEmpty, bytes.last == 0x0A else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Session JSONL must end with LF (0x0A)")
        }
        var lines: [Data] = []
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex {
            guard let nl = bytes[cursor...].firstIndex(of: 0x0A) else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Unterminated JSONL line")
            }
            lines.append(Data(bytes[cursor..<nl]))
            cursor = bytes.index(after: nl)
        }
        guard !lines.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Empty session JSONL")
        }

        var state = ProjectionState()
        try state.consumeHeader(lines[0])
        for lineIndex in 1..<lines.count {
            try state.consumeEvent(lines[lineIndex], lineNumber: lineIndex + 1, transcript: transcript)
        }

        // Preserve lines 2..N verbatim so appending preserves byte-for-byte prefix for `_extends`.
        let firstNewline = bytes.firstIndex(of: 0x0A)!
        let bodyStart = bytes.index(after: firstNewline)
        let rawBody = bodyStart < bytes.endIndex ? Data(bytes[bodyStart...]) : Data()
        return try state.finish(requireNonEmptyRuns: requireNonEmptyRuns, rawEventBody: rawBody)
    }

    /// Streaming line-by-line JSONL projection parser avoiding whole-file RAM spikes on iOS.
    public static func parseProjection(
        fileURL: URL,
        maxLineBytes: Int = defaultMaxLineBytes,
        requireNonEmptyRuns: Bool = true
    ) throws -> ChatSessionProjection {
        let fh: FileHandle
        do {
            fh = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw SyncCoreError.storage(detail: "Failed opening session JSONL: \(error)")
        }
        defer { try? fh.close() }

        var state = ProjectionState()
        var pending = Data()
        var lineCount = 0
        var sawAnyBytes = false
        let chunkSize = 262_144

        while true {
            let chunk: Data?
            do {
                chunk = try fh.read(upToCount: chunkSize)
            } catch {
                throw SyncCoreError.storage(detail: "Failed reading session JSONL: \(error)")
            }
            guard let slice = chunk, !slice.isEmpty else { break }
            sawAnyBytes = true
            pending.append(slice)

            var scanStart = pending.startIndex
            while let nl = pending[scanStart...].firstIndex(of: 0x0A) {
                let lineLen = pending.distance(from: scanStart, to: nl)
                guard lineLen <= maxLineBytes else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "JSONL line exceeds maxLineBytes (\(maxLineBytes))")
                }
                let lineData = Data(pending[scanStart..<nl])
                lineCount += 1
                if lineCount == 1 {
                    try state.consumeHeader(lineData)
                } else {
                    try state.consumeEvent(lineData, lineNumber: lineCount, transcript: nil)
                }
                scanStart = pending.index(after: nl)
            }
            if scanStart > pending.startIndex {
                pending.removeSubrange(pending.startIndex..<scanStart)
            }
            if pending.count > maxLineBytes {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Unterminated JSONL line exceeds maxLineBytes (\(maxLineBytes))")
            }
        }

        guard sawAnyBytes, lineCount >= 1 else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Empty session JSONL")
        }
        guard pending.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Session JSONL must end with LF (0x0A)")
        }
        return try state.finish(requireNonEmptyRuns: requireNonEmptyRuns, rawEventBody: Data())
    }

    /// Streaming check returning `true` when `newURL` strictly extends `oldURL` across lines 2..N.
    public static func extends(oldURL: URL, newURL: URL) throws -> Bool {
        let oldFh = try FileHandle(forReadingFrom: oldURL)
        defer { try? oldFh.close() }
        let newFh = try FileHandle(forReadingFrom: newURL)
        defer { try? newFh.close() }

        guard let oldOffset = try findFirstLineEnd(in: oldFh),
              let newOffset = try findFirstLineEnd(in: newFh)
        else { return false }
        try oldFh.seek(toOffset: oldOffset)
        try newFh.seek(toOffset: newOffset)

        let chunkSize = 262_144
        while true {
            guard let oldChunk = try oldFh.read(upToCount: chunkSize), !oldChunk.isEmpty else {
                return true
            }
            var collected = Data()
            collected.reserveCapacity(oldChunk.count)
            while collected.count < oldChunk.count {
                guard let part = try newFh.read(upToCount: oldChunk.count - collected.count), !part.isEmpty else {
                    return false
                }
                collected.append(part)
            }
            if collected != oldChunk {
                return false
            }
        }
    }

    private static func findFirstLineEnd(in fh: FileHandle) throws -> UInt64? {
        var offset: UInt64 = 0
        while true {
            guard let chunk = try fh.read(upToCount: 65_536), !chunk.isEmpty else {
                return nil
            }
            if let nl = chunk.firstIndex(of: 0x0A) {
                return offset + UInt64(chunk.distance(from: chunk.startIndex, to: nl)) + 1
            }
            offset += UInt64(chunk.count)
        }
    }

    /// Streaming SHA-256 hex digest of a file without loading it into memory.
    public static func sha256Hex(fileURL: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: 262_144), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Streaming atomic file copy with optional post-copy SHA-256 verification.
    public static func copyAtomically(from sourceURL: URL, to targetURL: URL, expectedSha256: String? = nil) throws {
        let fm = FileManager.default
        let dir = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        do {
            guard fm.createFile(atPath: tmp.path, contents: nil) else {
                throw SyncCoreError.storage(detail: "Failed creating temp file for session copy")
            }
            let src = try FileHandle(forReadingFrom: sourceURL)
            defer { try? src.close() }
            let dst = try FileHandle(forWritingTo: tmp)
            defer { try? dst.close() }
            var hasher = SHA256()
            while let chunk = try src.read(upToCount: 262_144), !chunk.isEmpty {
                try dst.write(contentsOf: chunk)
                hasher.update(data: chunk)
            }
            try dst.synchronize()
            try dst.close()
            if let exp = expectedSha256 {
                let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard utf8Equal(actual, exp) else {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_SNAPSHOT", detail: "Session file changed during copy")
                }
            }
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: targetURL)
            }
        } catch let err as SyncCoreError {
            try? fm.removeItem(at: tmp)
            throw err
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed copying session file: \(error)")
        }
    }

    /// Append a portable turn, with optional intermediate tool exchanges,
    /// preserving all prior event lines (lines 2..N) byte-for-byte so Windows `_extends()` fast-forwards cleanly.
    public static func appendCompletedTurn(
        existingBytes: Data?,
        sessionId: String,
        traceId: String,
        name: String,
        runId: String,
        question: String,
        reference: String? = nil,
        answer: String,
        retryOf: String? = nil,
        inputTokens: Int64? = nil,
        outputTokens: Int64? = nil,
        startedAt: String,
        answerAt: String,
        endedAt: String,
        eventUUIDs: [String]? = nil,
        imageIds: [String] = [],
        imageScope: String = "",
        exchanges: [ToolExchange] = []
    ) throws -> Data {
        if !utf8Equal(sessionId, defaultChatSessionId) {
            _ = try validateCanonicalLowercaseUUID(sessionId)
        }
        let validTrace = try validateCanonicalLowercaseUUID(traceId)
        guard isValidRunId(runId) else {
            throw SyncCoreError.validation(code: "INVALID_RUN_ID", detail: "Invalid run_id '\(runId)'")
        }
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_CHAT_ANSWER", detail: "Completed turn answer cannot be empty")
        }
        _ = try parseUtcMicros(startedAt)
        _ = try parseUtcMicros(answerAt)
        _ = try parseUtcMicros(endedAt)

        let priorBody: Data
        let createdAt: String
        let effectiveName: String
        let baseSeq: Int64
        let turnNum: Int64

        if let existing = existingBytes {
            let proj = try parseProjection(bytes: existing, requireNonEmptyRuns: false)
            guard utf8Equal(proj.sessionId, sessionId), utf8Equal(proj.traceId, validTrace) else {
                throw SyncCoreError.validation(code: "SESSION_IDENTITY_MISMATCH", detail: "Existing JSONL identity does not match target session")
            }
            priorBody = proj.rawEventBody
            createdAt = proj.createdAt
            effectiveName = name.isEmpty ? proj.name : name
            baseSeq = proj.nextSeq
            turnNum = Int64(proj.runs.count + 1)
        } else {
            priorBody = Data()
            createdAt = startedAt
            effectiveName = name
            baseSeq = 1
            turnNum = 1
        }

        let uuids: [String]
        if let provided = eventUUIDs {
            guard provided.count == 4 else {
                throw SyncCoreError.validation(code: "INVALID_UUID", detail: "Expected exactly 4 event UUIDs")
            }
            uuids = try provided.map { try validateCanonicalLowercaseUUID($0) }
        } else {
            uuids = (0..<4).map { _ in randomLowercaseUUIDv4() }
        }

        let metaLine = try encodeLine(
            .object([
                (key: "created_at", value: .string(createdAt)),
                (key: "cwd", value: .string(".")),
                (key: "extra", value: .object([
                    (key: "lifeprism", value: .object([
                        (key: "session_id", value: .string(sessionId)),
                        (key: "version", value: .int(1)),
                    ])),
                ])),
                (key: "format_version", value: .int(1)),
                (key: "name", value: .string(effectiveName)),
                (key: "parent_session_id", value: .null),
                (key: "session_id", value: .string(validTrace)),
                (key: "type", value: .string("meta_data")),
                (key: "updated_at", value: .string(endedAt)),
            ])
        )

        let refVal: JSONValue = reference.map(JSONValue.string) ?? .null
        let retryVal: JSONValue = retryOf.map(JSONValue.string) ?? .null
        var startFields: [(key: String, value: JSONValue)] = [
            (key: "created_at", value: .string(startedAt)),
            (key: "question", value: .string(question)),
            (key: "reference", value: refVal),
            (key: "retry_of", value: retryVal),
            (key: "run_id", value: .string(runId)),
        ]
        if !imageIds.isEmpty {
            startFields.append(("image_ids", .array(imageIds.map(JSONValue.string))))
            startFields.append(("image_scope", .string(imageScope)))
        }
        let turnStartLp: JSONValue = .object(startFields)
        let turnStartLine = try encodeLine(
            .object([
                (key: "data", value: .object([
                    (key: "extra", value: .object([
                        (key: "lifeprism", value: turnStartLp),
                    ])),
                ])),
                (key: "seq", value: .int(baseSeq)),
                (key: "source_event_seqs", value: .null),
                (key: "step", value: .null),
                (key: "surface_op", value: .null),
                (key: "timestamp", value: .string(startedAt)),
                (key: "turn", value: .int(turnNum)),
                (key: "type", value: .string("turn/start")),
                (key: "uuid", value: .string(uuids[0])),
            ])
        )

        let userMsgLine = try encodeLine(
            .object([
                (key: "data", value: .object([
                    (key: "message", value: .object([
                        (key: "content", value: .string(userPrompt(question, reference))),
                        (key: "role", value: .string("user")),
                    ])),
                ])),
                (key: "seq", value: .int(baseSeq + 1)),
                (key: "source_event_seqs", value: .null),
                (key: "step", value: .null),
                (key: "surface_op", value: .string("append")),
                (key: "timestamp", value: .string(startedAt)),
                (key: "turn", value: .int(turnNum)),
                (key: "type", value: .string("user/message")),
                (key: "uuid", value: .string(uuids[1])),
            ])
        )

        var intermediates = Data()
        var next = baseSeq + 2
        for (index, exchange) in exchanges.enumerated() {
            func event(_ type: String, _ data: [String: Any], append: Bool, sources: [Int64]? = nil) throws {
                let row: [String: Any] = [
                    "type": type, "data": data, "timestamp": answerAt, "seq": next,
                    "turn": turnNum, "step": index + 1, "uuid": randomLowercaseUUIDv4(),
                    "surface_op": append ? "append" as Any : NSNull(),
                    "source_event_seqs": sources as Any? ?? NSNull(),
                ]
                intermediates.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]))
                intermediates.append(0x0A)
                next += 1
            }
            let calls = (exchange.assistant.toolCalls ?? []).map { call -> [String: Any] in
                let args = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any]
                return ["id": call.id, "name": call.name, "arguments": args as Any? ?? call.arguments, "truncated": false]
            }
            try event("step/start", [:], append: false)
            let message: [String: Any] = ["role": "assistant", "content": exchange.assistant.content, "tool_calls": calls]
            try event("assistant/message", ["message": message], append: true, sources: [])
            for (call, result) in zip(calls, exchange.results) {
                let id = result.toolCallID ?? ""
                let name = call["name"] as? String ?? ""
                try event("tool/call", ["call_id": id, "tool_name": name, "arguments": call["arguments"] ?? [:]], append: false)
                let tool = ["role": "tool", "content": result.content, "tool_call_id": id]
                try event("tool/result", ["call_id": id, "tool_name": name, "message": tool], append: true, sources: [next - 1])
            }
            try event("step/end", ["reason_type": "success", "reason_text": ""], append: false)
        }

        var assistantDataPairs: [(key: String, value: JSONValue)] = [
            (key: "message", value: .object([
                (key: "content", value: .string(answer)),
                (key: "role", value: .string("assistant")),
            ])),
        ]
        if inputTokens != nil || outputTokens != nil {
            let inp = inputTokens ?? 0
            let outp = outputTokens ?? 0
            guard inp >= 0, outp >= 0, inp <= Int64.max - outp else {
                throw SyncCoreError.validation(code: "INVALID_CHAT_USAGE", detail: "Invalid token usage")
            }
            assistantDataPairs.append((key: "usage", value: .object([
                (key: "completion_tokens", value: .int(outp)),
                (key: "prompt_tokens", value: .int(inp)),
                (key: "total_tokens", value: .int(inp + outp)),
            ])))
        }
        let assistantMsgLine = try encodeLine(
            .object([
                (key: "data", value: .object(assistantDataPairs)),
                (key: "seq", value: .int(next)),
                (key: "source_event_seqs", value: .array([])),
                (key: "step", value: .null),
                (key: "surface_op", value: .string("append")),
                (key: "timestamp", value: .string(answerAt)),
                (key: "turn", value: .int(turnNum)),
                (key: "type", value: .string("assistant/message")),
                (key: "uuid", value: .string(uuids[2])),
            ])
        )

        let inTokVal: JSONValue = inputTokens.map(JSONValue.int) ?? .null
        let outTokVal: JSONValue = outputTokens.map(JSONValue.int) ?? .null
        let turnEndLp: JSONValue = .object([
            (key: "error", value: .string("")),
            (key: "input_tokens", value: inTokVal),
            (key: "output_tokens", value: outTokVal),
            (key: "state", value: .string("completed")),
        ])
        let turnEndLine = try encodeLine(
            .object([
                (key: "data", value: .object([
                    (key: "error_type", value: .string("")),
                    (key: "extra", value: .object([
                        (key: "lifeprism", value: turnEndLp),
                    ])),
                    (key: "reason_text", value: .string("")),
                    (key: "reason_type", value: .string("success")),
                ])),
                (key: "seq", value: .int(next + 1)),
                (key: "source_event_seqs", value: .null),
                (key: "step", value: .null),
                (key: "surface_op", value: .null),
                (key: "timestamp", value: .string(endedAt)),
                (key: "turn", value: .int(turnNum)),
                (key: "type", value: .string("turn/end")),
                (key: "uuid", value: .string(uuids[3])),
            ])
        )

        var out = Data()
        out.append(metaLine)
        out.append(priorBody)
        out.append(turnStartLine)
        out.append(userMsgLine)
        out.append(intermediates)
        out.append(assistantMsgLine)
        out.append(turnEndLine)
        return out
    }

    /// Returns `true` when `newData` strictly extends `oldData` across lines 2..N (ignoring refreshed `meta_data` line 1).
    public static func extends(oldData: Data, newData: Data) -> Bool {
        guard let oldNL = oldData.firstIndex(of: 0x0A),
              let newNL = newData.firstIndex(of: 0x0A)
        else { return false }
        let oldBody = oldData[oldData.index(after: oldNL)...]
        let newBody = newData[newData.index(after: newNL)...]
        guard newBody.count >= oldBody.count else { return false }
        return newBody.prefix(oldBody.count).elementsEqual(oldBody)
    }

    private static func encodeLine(_ value: JSONValue) throws -> Data {
        let jsonStr = try CanonicalJSON.encodeValue(value)
        var data = Data(jsonStr.utf8)
        data.append(0x0A)
        return data
    }

    private static func parseJSONObject(_ line: Data) throws -> [String: Any] {
        do {
            let obj = try JSONSerialization.jsonObject(with: line, options: [])
            guard let dict = obj as? [String: Any] else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "JSONL line must be a JSON object")
            }
            return dict
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_SESSION_JSONL", detail: "Invalid JSON line: \(error)")
        }
    }
}
