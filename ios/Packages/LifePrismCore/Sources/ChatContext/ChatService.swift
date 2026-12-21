import Foundation
import LifePrismInfra
import LifePrismShared

public final class ChatService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let files: SessionFilesManager

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, files: SessionFilesManager) {
        self.db = db
        self.files = files
    }

    public func listSessions() throws -> [ChatSessionSummary] {
        try db.inRead {
            try db.queryAll(
                """
                SELECT s.id, s.name, s.trace_id, s.installed_sha, s.generation,
                       (SELECT COUNT(*) FROM chat_turns t WHERE t.session_id = s.id) AS turn_cnt,
                       (SELECT t.question FROM chat_turns t WHERE t.session_id = s.id ORDER BY t.seq DESC LIMIT 1) AS last_q,
                       (SELECT t.created_at FROM chat_turns t WHERE t.session_id = s.id ORDER BY t.seq DESC LIMIT 1) AS last_ts
                FROM chat_sessions s
                ORDER BY COALESCE(last_ts, '') DESC, s.id ASC
                """
            ) { stmt in
                ChatSessionSummary(
                    id: stmt.text(0),
                    name: stmt.text(1),
                    traceId: stmt.optionalText(2),
                    installedSha: stmt.optionalText(3),
                    generation: stmt.int64(4),
                    turnCount: Int(stmt.int64(5)),
                    lastQuestionPreview: stmt.optionalText(6),
                    lastUpdatedAt: stmt.optionalText(7)
                )
            }
        }
    }

    public func getHistory(sessionId: String) throws -> [ChatTurnRecord] {
        try db.inRead {
            try db.queryAll(
                """
                SELECT t.seq, t.session_id, t.created_at, t.question, t.reference, t.current_run,
                       COALESCE(r.answer, ''), COALESCE(r.state, 'completed'), COALESCE(r.error, ''),
                       r.input_tokens, r.output_tokens
                FROM chat_turns t
                LEFT JOIN chat_runs r ON r.id = t.current_run
                WHERE t.session_id = ?
                ORDER BY t.seq ASC
                """,
                params: [.text(sessionId)]
            ) { stmt in
                ChatTurnRecord(
                    seq: stmt.int64(0),
                    sessionId: stmt.text(1),
                    createdAt: stmt.text(2),
                    question: stmt.text(3),
                    reference: stmt.optionalText(4),
                    currentRunId: stmt.text(5),
                    answer: stmt.text(6),
                    state: stmt.text(7),
                    error: stmt.text(8),
                    inputTokens: stmt.optionalInt64(9),
                    outputTokens: stmt.optionalInt64(10)
                )
            }
        }
    }

    @discardableResult
    public func ensureSession(sessionId: String = defaultChatSessionId, name: String = "默认会话") throws -> (sessionId: String, traceId: String) {
        if !utf8Equal(sessionId, defaultChatSessionId) {
            _ = try validateCanonicalLowercaseUUID(sessionId)
        }
        return try db.inTransaction {
            let existing: (String, String?)? = try db.queryOne(
                "SELECT id, trace_id FROM chat_sessions WHERE id = ?",
                params: [.text(sessionId)]
            ) { ($0.text(0), $0.optionalText(1)) }
            if let existing = existing {
                if let tid = existing.1 {
                    return (existing.0, tid)
                }
                let tid = randomLowercaseUUIDv4()
                try db.execute(
                    "UPDATE chat_sessions SET trace_id = ? WHERE id = ?",
                    params: [.text(tid), .text(sessionId)]
                )
                return (existing.0, tid)
            }
            let tid = randomLowercaseUUIDv4()
            try db.execute(
                "INSERT INTO chat_sessions(id, name, trace_id, installed_sha, generation) VALUES (?, ?, ?, NULL, 0)",
                params: [.text(sessionId), .text(name), .text(tid)]
            )
            return (sessionId, tid)
        }
    }

    @discardableResult
    public func createSession(name: String) throws -> (sessionId: String, traceId: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = randomLowercaseUUIDv4()
        return try ensureSession(sessionId: sid, name: trimmed.isEmpty ? "新对话" : trimmed)
    }

    /// Persist a completed user+assistant turn into portable myagent JSONL v1, rebuild local projection,
    /// and publish an immutable snapshot to `chat_session_files` so Windows receives it on next sync.
    @discardableResult
    public func appendCompletedTurn(
        sessionId: String = defaultChatSessionId,
        sessionName: String = "默认会话",
        question: String,
        reference: String? = nil,
        answer: String,
        runId: String? = nil,
        inputTokens: Int64? = nil,
        outputTokens: Int64? = nil
    ) throws -> ChatTurnRecord {
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuestion.isEmpty else {
            throw SyncCoreError.validation(code: "EMPTY_QUESTION", detail: "Chat question cannot be empty")
        }
        let (_, traceId) = try ensureSession(sessionId: sessionId, name: sessionName)
        let liveURL = try files.liveFileURL(traceId: traceId)
        let existingBytes: Data? = FileManager.default.fileExists(atPath: liveURL.path)
            ? try Data(contentsOf: liveURL)
            : nil

        let nowUs = db.clock.nowUtcMicros()
        let startedAt = formatUtcMicros(nowUs)
        let answerAt = formatUtcMicros(nowUs + 1)
        let endedAt = formatUtcMicros(nowUs + 2)
        let finalRunId = runId ?? "ios-\(randomShortHex12())"

        let updatedBytes = try SessionJournal.appendCompletedTurn(
            existingBytes: existingBytes,
            sessionId: sessionId,
            traceId: traceId,
            name: sessionName,
            runId: finalRunId,
            question: cleanQuestion,
            reference: reference,
            answer: answer,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            startedAt: startedAt,
            answerAt: answerAt,
            endedAt: endedAt
        )
        let projection = try SessionJournal.parseProjection(bytes: updatedBytes, requireNonEmptyRuns: true)
        try files.writeAtomically(data: updatedBytes, to: liveURL)
        let digest = sha256Hex(updatedBytes)
        try db.inTransaction {
            try files.rebuildProjectionInTransaction(projection: projection, installedSha: digest)
        }
        try files.publish(sessionId: sessionId, traceId: traceId)

        guard let latest = try getHistory(sessionId: sessionId).last else {
            throw SyncCoreError.storage(detail: "Failed to read appended chat turn")
        }
        return latest
    }

    public func deleteSession(sessionId: String) throws {
        try db.inTransaction {
            let currentTrace: String? = (try db.queryOne(
                "SELECT trace_id FROM chat_sessions WHERE id = ?",
                params: [.text(sessionId)]
            ) { $0.optionalText(0) }).flatMap { $0 }
            if let currentTrace = currentTrace {
                let url = try files.liveFileURL(traceId: currentTrace)
                if FileManager.default.fileExists(atPath: url.path) {
                    try files.archiveLiveFile(url)
                    try? FileManager.default.removeItem(at: url)
                }
            }
            if let prev = try ChatSessionSyncAdapter.fetchManifest(db: db, sid: sessionId), !prev.isDeleted {
                let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: prev.updatedAt)
                let seq = try db.nextSyncSeq()
                let tomb = try prev.with(
                    updatedAt: ts,
                    updatedBy: instanceId,
                    deletedAt: .some(ts),
                    receivedFromPeer: .some(nil),
                    syncSeq: seq
                )
                try ChatSessionSyncAdapter.saveManifest(db: db, row: tomb)
            }
            try db.execute("DELETE FROM chat_sessions WHERE id = ?", params: [.text(sessionId)])
        }
    }

    private struct SessionVersion: Equatable {
        let name: String
        let trace: String?
        let generation: Int64
        let installed: String?
    }

    private func sessionVersion(_ id: String) throws -> SessionVersion? {
        let value = try db.queryOne(
            "SELECT name, trace_id, generation, installed_sha FROM chat_sessions WHERE id = ?",
            params: [.text(id)]
        ) { SessionVersion(name: $0.text(0), trace: $0.optionalText(1), generation: $0.int64(2), installed: $0.optionalText(3)) }
        if let manifest = try ChatSessionSyncAdapter.fetchManifest(db: db, sid: id) {
            guard !manifest.isDeleted, case .string(let hash) = manifest.payloadValue(for: "sha256"),
                  value?.installed == hash else {
                throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话已删除或正在同步，请刷新后重试。")
            }
        }
        return value
    }

    /// Take a read snapshot without holding a database lock during network activity.
    @discardableResult
    public func sendMessageStreaming(
        sessionId: String = defaultChatSessionId,
        sessionName: String = "默认会话",
        question: String,
        reference: String? = nil,
        config: LlmProviderConfig,
        llmClient: any LlmClientProtocol,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> ChatTurnRecord {
        try Task.checkCancellation()
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            throw SyncCoreError.validation(code: "EMPTY_QUESTION", detail: "请输入消息。")
        }
        let (version, history) = try db.inRead {
            (try sessionVersion(sessionId), try getHistory(sessionId: sessionId))
        }
        var messages: [LlmMessage] = []
        if !config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(LlmMessage(role: "system", content: config.systemPrompt))
        }
        for turn in history where turn.state == "completed" {
            messages.append(LlmMessage(role: "user", content: turn.question))
            messages.append(LlmMessage(role: "assistant", content: turn.answer))
        }
        messages.append(LlmMessage(role: "user", content: question))

        var result: (text: String, usage: LlmUsage)?
        let stream = llmClient.streamCompletion(config: config, messages: messages)
        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .delta(let chunk):
                await onDelta(chunk)
            case .completed(let fullText, let usage):
                result = (fullText, usage)
            }
        }
        try Task.checkCancellation()
        guard let result else {
            throw SyncCoreError.network(statusCode: nil, code: "INCOMPLETE_LLM_RESPONSE", detail: "回复中断，请重试。")
        }
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.network(statusCode: nil, code: "EMPTY_LLM_RESPONSE", detail: "LLM returned an empty response")
        }
        return try db.inTransaction {
            try Task.checkCancellation()
            guard try sessionVersion(sessionId) == version else {
                throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话已更新，请刷新后重试。")
            }
            return try appendCompletedTurn(
                sessionId: sessionId,
                sessionName: version?.name ?? sessionName,
                question: question,
                reference: reference,
                answer: result.text,
                inputTokens: result.usage.inputTokens,
                outputTokens: result.usage.outputTokens
            )
        }
    }
}
