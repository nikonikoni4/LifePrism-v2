import AgentPrompts
import Foundation
import LifePrismInfra
import LifePrismShared

public final class ChatService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let files: SessionFilesManager

    public var instanceId: String { db.instanceId }

    private let images: (any ChatImageStore)?

    public func image(id: String, session: String) throws -> Data? {
        try images?.load(id, session: session)
    }

    private let provider: (any ChatToolProvider)?

    public init(db: SqliteDatabase, files: SessionFilesManager, images: (any ChatImageStore)? = nil,
                provider: (any ChatToolProvider)? = nil) {
        self.provider = provider
        self.images = images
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
                       r.input_tokens, r.output_tokens, t.image_ids, t.image_scope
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
                    outputTokens: stmt.optionalInt64(10),
                    imageIds: stmt.text(11).split(separator: ",").map(String.init),
                    imageScope: stmt.text(12)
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
        outputTokens: Int64? = nil,
        retryOf: String? = nil,
        imageIds: [String] = [],
        imageScope: String = "",
        exchanges: [ToolExchange] = []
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
            retryOf: retryOf,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            startedAt: startedAt,
            answerAt: answerAt,
            endedAt: endedAt,
            imageIds: imageIds,
            imageScope: imageScope,
            exchanges: exchanges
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
            try images?.removeAll(session: sessionId)
            try db.execute("DELETE FROM chat_tool_actions WHERE session_id = ?", params: [.text(sessionId)])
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

    /// Paired results in journal order, grouped by completed run. Local decisions live in AgentTools.actions.
    public func toolActivity(sessionId: String) throws -> [String: [ChatToolActivity]] {
        let version = try db.inRead { try sessionVersion(sessionId) }
        let rows = try transcript(sessionId, version)
        guard try db.inRead({ try sessionVersion(sessionId) }) == version else {
            throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话已更新，请刷新后重试。")
        }
        return rows.filter { !$0.value.isEmpty }.mapValues { $0.compactMap(\.activity) }
    }

    private func transcript(_ session: String, _ version: SessionVersion?) throws -> [String: [ChatTranscript.Entry]] {
        guard let digest = version?.installed else { return [:] }
        let transcript = ChatTranscript()
        guard let data = try files.snapshots.readBytes(digest), sha256Hex(data) == digest else {
            throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话正在同步，请刷新后重试。")
        }
        let journal = try SessionJournal.parseProjection(bytes: data, transcript: transcript)
        guard journal.sessionId == session, journal.traceId == version?.trace else {
            throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话与当前版本不一致。")
        }
        return transcript.history(journal.runs)
    }

    private func renderPrompt(config: LlmProviderConfig, agentsMD: String, tools: [ChatTool],
                              decisions: String) throws -> RenderedPrompt {
        let now = Date(timeIntervalSince1970: Double(db.clock.nowUtcMicros()) / 1_000_000)
        let zone = TimeZone.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        let minutes = zone.secondsFromGMT(for: now) / 60
        let offset = String(format: "UTC%@%02d:%02d", minutes < 0 ? "-" : "+", abs(minutes) / 60, abs(minutes) % 60)
        return try PromptRegistry.load().render(tools: tools, values: [
            "platform": "iOS", "local_time": formatter.string(from: now), "timezone": offset,
            "bot_name": "小屿", "model_prompt": config.systemPrompt, "agents_md": agentsMD,
            "recent_decisions": decisions,
        ])
    }

    /// Take a read snapshot without holding a database lock during network activity.
    @discardableResult
    public func sendMessageStreaming(
        sessionId: String = defaultChatSessionId,
        sessionName: String = "默认会话",
        question: String,
        reference: String? = nil,
        photos: [Data] = [],
        retry: ChatTurnRecord? = nil,
        config: LlmProviderConfig,
        agentsMD: String = "",
        llmClient: any LlmClientProtocol,
        requestID: UUID = UUID(),
        onStepReset: @Sendable () async -> Void = {},
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> ChatTurnRecord {
        try Task.checkCancellation()
        guard photos.count <= ChatImages.limit, (photos.isEmpty || images != nil),
              photos.allSatisfy({ $0.count <= ChatImages.byteLimit && $0.starts(with: [0xff, 0xd8, 0xff])
                && $0.suffix(2).elementsEqual([0xff, 0xd9]) }) else {
            throw SyncCoreError.validation(code: "INVALID_CHAT_IMAGE", detail: "每次最多发送 4 张图片，单张不超过 3 MiB。")
        }
        let scope = ChatImages.scope(config)
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = trimmed.isEmpty && !photos.isEmpty ? "[图片]" : trimmed
        guard !question.isEmpty else {
            throw SyncCoreError.validation(code: "EMPTY_QUESTION", detail: "请输入消息。")
        }
        let (version, history) = try db.inRead {
            (try sessionVersion(sessionId), try getHistory(sessionId: sessionId))
        }
        // The composer keeps this identity across transport retries, including a lost tool follow-up.
        let run = "ios-" + requestID.uuidString.lowercased()
        if let existing = history.first(where: { $0.currentRunId == run }) {
            guard existing.question == question, existing.reference == reference, existing.state == "completed",
                  existing.imageIds.count == photos.count else {
                throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "消息已变化，请重新发送。")
            }
            return existing
        }
        var currentPhotos = photos
        if let retry {
            guard retry == history.last, retry.state != "completed", retry.question == question,
                  retry.reference == reference, photos.isEmpty else {
                throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "只能重试最后一条未完成的消息。")
            }
            if !retry.imageIds.isEmpty {
                guard retry.imageScope == scope, let images else {
                    throw SyncCoreError.conflict(code: "MODEL_CHANGED", detail: "模型已更换，请重新选择要发送的图片。")
                }
                for id in retry.imageIds {
                    guard let data = try images.load(id, session: sessionId) else {
                        throw SyncCoreError.storage(detail: "图片尚未同步完成，请稍后重试。")
                    }
                    currentPhotos.append(data)
                }
            }
        }
        let past = try transcript(sessionId, version).mapValues { $0.map(\.message) }
        let tools = try provider?.tools(session: sessionId, run: run) ?? []
        let reminder = try provider?.reminder(session: sessionId) ?? ""
        let preference = agentsMD.isEmpty ? reminder : agentsMD
        guard preference.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count <= 32 * 1024 else {
            throw SyncCoreError.validation(code: "AGENTS_TOO_LONG", detail: "AGENTS.md 内容过长，请精简后再试。")
        }
        let prompt = try renderPrompt(config: config, agentsMD: preference,
                                      tools: tools, decisions: provider?.recentDecisions(session: sessionId) ?? "")
        var messages = [LlmMessage(role: "system", content: prompt.system)]
        if !prompt.reminder.isEmpty {
            messages.append(LlmMessage(role: "user", content: "<system-reminder>\(prompt.reminder)</system-reminder>"))
        }
        messages += ChatImages.messages(history: history, tools: past, scope: scope, remaining: ChatImages.limit - currentPhotos.count, store: images)
        // Attach only to the outgoing request. JSONL and retries keep the original question.
        let body = userPrompt(question, reference)
        let current = prompt.runtime.isEmpty ? body : body + "\n\n" + prompt.runtime
        messages.append(LlmMessage(role: "user", content: current, images: currentPhotos))

        var agent = AgentTurn(tools: tools, config: config, client: llmClient, messages: messages)
        func validate() throws {
            guard try sessionVersion(sessionId) == version else {
                throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话已更新，请刷新后重试。")
            }
        }
        let answer = try await agent.run(onDelta: onDelta, reset: onStepReset, validate: {
            try db.inRead { try validate() }
        }) { tool, call in
            try db.inTransaction {
                try validate()
                return try tool.execute(call)
            }
        }
        try Task.checkCancellation()
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.network(statusCode: nil, code: "EMPTY_LLM_RESPONSE", detail: "LLM returned an empty response")
        }
        return try db.inTransaction {
            try Task.checkCancellation()
            guard try sessionVersion(sessionId) == version else {
                throw SyncCoreError.conflict(code: "CHAT_SESSION_CHANGED", detail: "会话已更新，请刷新后重试。")
            }
            var ids = retry?.imageIds ?? []
            if let images {
                for (index, photo) in photos.enumerated() {
                    ids.append(try images.save(photo, session: sessionId, index: index))
                }
            }
            try Task.checkCancellation()
            return try appendCompletedTurn(
                sessionId: sessionId,
                sessionName: version?.name ?? sessionName,
                question: question,
                reference: reference,
                answer: answer,
                runId: run,
                inputTokens: agent.usage.inputTokens,
                outputTokens: agent.usage.outputTokens,
                retryOf: retry?.currentRunId,
                imageIds: ids,
                imageScope: ids.isEmpty ? "" : scope,
                exchanges: agent.exchanges
            )
        }
    }
}
