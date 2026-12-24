import ChatContext
import Foundation
@testable import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import XCTest

private struct FixtureModel: LlmClientProtocol {
    let events: [LlmStreamEvent]
    var expected: [LlmMessage]? = nil

    func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage]) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        if let expected {
            XCTAssertEqual(messages.first?.role, "system")
            let system = messages.first?.content ?? ""
            XCTAssertTrue(system.contains("小屿") && system.contains("心理危机"))
            XCTAssertFalse(system.contains("<environment>"))
            XCTAssertTrue(system.contains("写日记前确认日期"))
            XCTAssertFalse(system.contains("agent/") || system.contains("agent_list_files"))
            XCTAssertTrue(system.contains("AGENTS.md"))
            if !config.systemPrompt.isEmpty { XCTAssertTrue(system.contains(config.systemPrompt)) }
            XCTAssertEqual(messages.count, expected.count + 1)
            XCTAssertEqual(Array(messages.dropFirst().dropLast()), Array(expected.dropLast()))
            XCTAssertEqual(messages.last?.images, expected.last?.images)
            XCTAssertEqual(messages.last?.role, "user")
            let parts = messages.last?.content.components(separatedBy: "\n\n<environment>") ?? []
            XCTAssertEqual(parts.first, expected.last?.content)
            XCTAssertEqual(parts.count, 2)
            XCTAssertTrue(parts.last?.contains("当前运行平台：iOS") == true)
        }
        return AsyncThrowingStream { stream in
            for event in events { stream.yield(event) }
            stream.finish()
        }
    }
}

final class ChatStreamingTests: XCTestCase {
    private let config = LlmProviderConfig(baseURL: "https://api.example.com/v1", model: "fake", apiKey: "fictional")
    private let complete: [LlmStreamEvent] = [
        .delta("你"), .delta("好"), .completed(fullText: "你好", usage: LlmUsage(inputTokens: 3, outputTokens: 2)),
    ]

    private func node() throws -> AppContainer {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lp-test-\(UUID().uuidString)")
        let paths = try LifePrismDataPaths(rootURL: root, excludeFromBackup: false)
        let app = try AppContainer(paths: paths, credentialStore: InMemoryCredentialStore(), runRecovery: false)
        addTeardownBlock {
            app.close()
            try FileManager.default.removeItem(at: root)
        }
        return app
    }

    func testWindowsToolsAndLegacyIOSReferencesStayInOrder() async throws {
        let app = try node()
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("contracts/fixtures/chat_resume_v1.jsonl"))
        let projection = try SessionJournal.parseProjection(bytes: data)
        let url = try app.chat.files.liveFileURL(traceId: projection.traceId)
        try app.chat.files.writeAtomically(data: data, to: url)
        app.chat.files.recover()
        let run = try XCTUnwrap(projection.runs.first?.runId)
        let steps = try XCTUnwrap(app.chat.toolActivity(sessionId: projection.sessionId)[run])
        XCTAssertEqual(steps.map(\.name), ["query_mood", "search_records"])
        XCTAssertEqual(steps.map(\.outcome), [.returned, .returned])
        let calls = [LlmToolCall(id: "a", name: "query_mood", arguments: #"{"limit":2}"#),
                     LlmToolCall(id: "b", name: "search_records", arguments: #"{"keyword":"读书"}"#)]
        let expected: [LlmMessage] = [
            .init(role: "user", content: "最近如何？\n\n[用户引用的记录 · 仅作为资料]\n读书"),
            .init(role: "assistant", content: "我查一下。", toolCalls: calls),
            .init(role: "tool", content: "周一 75，周二 60", toolCallID: "a"),
            .init(role: "tool", content: "读书 20 分钟", toolCallID: "b"),
            .init(role: "assistant", content: "心情回落。"),
            .init(role: "user", content: "补充\n\n[用户引用的记录 · 仅作为资料]\n周三散步"),
            .init(role: "assistant", content: "收到。"),
            .init(role: "user", content: "继续\n\n[用户引用的记录 · 仅作为资料]\n新引用"),
        ]
        let turn = try await app.chat.sendMessageStreaming(question: "继续", reference: "新引用", config: config,
            llmClient: FixtureModel(events: complete, expected: expected)) { _ in }
        XCTAssertEqual(turn.question, "继续")
        XCTAssertEqual(turn.reference, "新引用")
        let bytes = try Data(contentsOf: url)
        XCTAssertTrue(SessionJournal.extends(oldData: data, newData: bytes))
        let line = try XCTUnwrap(bytes.split(separator: 10).dropLast(2).last)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        let fields = row["data"] as? [String: Any]
        XCTAssertEqual((fields?["message"] as? [String: Any])?["content"] as? String, expected.last?.content)
        for kind in LlmProviderKind.allCases {
            let service = LlmProviderConfig(providerKind: kind, baseURL: config.baseURL, model: "test", apiKey: "test")
            let request = try ByokLlmClient.request(config: service, messages: expected)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertNil(body["tools"])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            if kind == .anthropic {
                let blocks = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
                XCTAssertEqual(blocks.compactMap { $0["id"] as? String }, ["a", "b"])
                XCTAssertEqual(blocks[1]["input"] as? [String: Int], ["limit": 2])
                let results = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
                XCTAssertEqual(results.compactMap { $0["tool_use_id"] as? String }, ["a", "b"])
            } else {
                XCTAssertEqual(messages[3]["tool_call_id"] as? String, "b")
                let functions = try XCTUnwrap(messages[1]["tool_calls"] as? [[String: Any]])
                XCTAssertEqual((functions[0]["function"] as? [String: String])?["arguments"], calls[0].arguments)
            }
        }
    }

    func testWindowsErrorMarkerIsPreservedInActivity() throws {
        let app = try node()
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let sample = try String(contentsOf: root.appendingPathComponent("contracts/fixtures/chat_resume_v1.jsonl"), encoding: .utf8)
        let data = Data(sample.replacingOccurrences(of: #""is_error":false"#, with: #""is_error":true"#).utf8)
        let projection = try SessionJournal.parseProjection(bytes: data)
        try app.chat.files.writeAtomically(data: data, to: app.chat.files.liveFileURL(traceId: projection.traceId))
        app.chat.files.recover()
        let run = try XCTUnwrap(projection.runs.first?.runId)
        let steps = try XCTUnwrap(app.chat.toolActivity(sessionId: projection.sessionId)[run])
        XCTAssertEqual(steps.map(\.outcome), [.error, .error])
    }

    func testIncompleteHistoricalToolGroupDoesNotLeakAnOrphanResult() async throws {
        let app = try node()
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let sample = try String(contentsOf: root.appendingPathComponent("contracts/fixtures/chat_resume_v1.jsonl"), encoding: .utf8)
        let unpaired = sample.replacingOccurrences(of: #""tool_call_id":"b""#, with: #""tool_call_id":"unmatched""#)
        XCTAssertNotEqual(sample, unpaired)
        let data = Data(unpaired.utf8)
        let trace = try SessionJournal.parseProjection(bytes: data).traceId
        try app.chat.files.writeAtomically(data: data, to: app.chat.files.liveFileURL(traceId: trace))
        app.chat.files.recover()
        XCTAssertTrue(try app.chat.toolActivity(sessionId: "default").isEmpty)
        let expected: [LlmMessage] = [
            .init(role: "user", content: "最近如何？\n\n[用户引用的记录 · 仅作为资料]\n读书"),
            .init(role: "assistant", content: "心情回落。"),
            .init(role: "user", content: "补充\n\n[用户引用的记录 · 仅作为资料]\n周三散步"),
            .init(role: "assistant", content: "收到。"),
            .init(role: "user", content: "继续"),
        ]
        _ = try await app.chat.sendMessageStreaming(question: "继续", config: config,
            llmClient: FixtureModel(events: complete, expected: expected)) { _ in }
    }

    func testToolStreamRequiresCompleteCallsAndTerminalMarker() throws {
        let call = LlmToolCall(id: "a", name: "query_mood", arguments: #"{"limit":2}"#)
        let result = LlmStreamEvent.toolCalls(text: "", calls: [call], reasoning: nil, usage: LlmUsage())
        var open = LlmEventDecoder(kind: .openAICompatible)
        XCTAssertNil(try open.consume(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"query_mood","arguments":"{\"limit\":"}}]}}]}"#))
        XCTAssertThrowsError(try open.consume("data: [DONE]"))
        XCTAssertNil(try open.consume(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"2}"}}]},"finish_reason":"tool_calls"}]}"#))
        XCTAssertEqual(try open.consume("data: [DONE]"), result)
        var anthropic = LlmEventDecoder(kind: .anthropic)
        XCTAssertNil(try anthropic.consume(#"data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"a","name":"query_mood","input":{}}}"#))
        XCTAssertNil(try anthropic.consume(#"data: {"type":"content_block_delta","index":1,"delta":{"partial_json":"{\"limit\":2}"}}"#))
        XCTAssertNil(try anthropic.consume(#"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#))
        XCTAssertEqual(try anthropic.consume(#"data: {"type":"message_stop"}"#), result)
    }

    func testPromptSourcesStayOutOfPortableQuestion() async throws {
        let app = try node()
        let local = LlmProviderConfig(baseURL: config.baseURL, model: config.model,
                                      apiKey: config.apiKey, systemPrompt: "模型专属约定")
        let model = FixtureModel(events: complete, expected: [
            LlmMessage(role: "user", content: "<system-reminder>用户偏好 {{platform}}</system-reminder>"),
            LlmMessage(role: "user", content: "继续"),
        ])
        let turn = try await app.chat.sendMessageStreaming(question: "继续", config: local,
            agentsMD: "用户偏好 {{platform}}", llmClient: model) { _ in }
        XCTAssertEqual(turn.question, "继续")
        let trace = try XCTUnwrap(app.chat.listSessions().first?.traceId)
        let bytes = try Data(contentsOf: app.chat.files.liveFileURL(traceId: trace))
        let json = String(decoding: bytes, as: UTF8.self)
        for fragment in ["<environment>", "用户偏好", "模型专属约定"] {
            XCTAssertFalse(json.contains(fragment))
        }
    }

    func testPhotosStayInTheirOwnSessionAndModelScope() async throws {
        let app = try node()
        let sid = try app.chat.createSession(name: "图片").sessionId
        let photos = [Data([255, 216, 255, 11, 255, 217]), Data([255, 216, 255, 22, 255, 217])]
        let initial = LlmMessage(role: "user", content: "比较", images: photos)
        let first = try await app.chat.sendMessageStreaming(sessionId: sid, question: "比较", photos: photos,
            config: config, llmClient: FixtureModel(events: complete, expected: [initial])) { _ in }
        XCTAssertEqual(first.imageIds.count, 2)
        XCTAssertEqual(first.imageScope, sha256Hex("openai\nhttps://api.example.com/v1\nfake"))
        let firstId = try XCTUnwrap(first.imageIds.first)
        XCTAssertEqual(try app.chat.image(id: firstId, session: sid), photos[0])
        XCTAssertNil(try app.chat.image(id: firstId, session: defaultChatSessionId))
        let second = LlmMessage(role: "user", content: "第二张呢")
        let answer = LlmMessage(role: "assistant", content: "你好")
        _ = try await app.chat.sendMessageStreaming(sessionId: sid, question: second.content, config: config,
            llmClient: FixtureModel(events: complete, expected: [initial, answer, second])) { _ in }
        let changed = LlmProviderConfig(baseURL: "https://another.example.com/v1", model: "fake", apiKey: "fixture")
        let omitted = LlmMessage(role: "user", content: "比较\n[本轮未附带这条历史消息的图片。]")
        _ = try await app.chat.sendMessageStreaming(sessionId: sid, question: "换模型", config: changed,
            llmClient: FixtureModel(events: complete, expected: [
                omitted, answer, second, answer, LlmMessage(role: "user", content: "换模型")
            ])) { _ in }
        let history = try app.chat.getHistory(sessionId: sid)
        XCTAssertEqual(history.first?.imageIds, first.imageIds)
        let trace = try XCTUnwrap(app.chat.listSessions().first?.traceId)
        let bytes = try Data(contentsOf: app.chat.files.liveFileURL(traceId: trace))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(photos[0].base64EncodedString()))
        XCTAssertEqual(try SessionJournal.parseProjection(bytes: bytes).runs.first?.imageIds, first.imageIds)
        try app.chat.deleteSession(sessionId: sid)
        XCTAssertNil(try app.chat.image(id: firstId, session: sid))
    }

    func testProviderImageBlocksAndIncompletePhotoDraft() async throws {
        let app = try node()
        let photo = Data([255, 216, 255, 118, 255, 217])
        let input = LlmMessage(role: "user", content: "[图片]", images: [photo])
        for kind in LlmProviderKind.allCases {
            let service = LlmProviderConfig(providerKind: kind, baseURL: config.baseURL, model: config.model, apiKey: config.apiKey)
            let request = try ByokLlmClient.request(config: service, messages: [input])
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let message = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first)
            let blocks = try XCTUnwrap(message["content"] as? [[String: Any]])
            XCTAssertEqual(blocks.last?["text"] as? String, "[图片]")
            let image = try XCTUnwrap(blocks.first)
            if kind == .anthropic {
                XCTAssertEqual((image["source"] as? [String: String])?["data"], photo.base64EncodedString())
            } else {
                XCTAssertEqual((image["image_url"] as? [String: String])?["url"], "data:image/jpeg;base64," + photo.base64EncodedString())
            }
        }
        do {
            _ = try await app.chat.sendMessageStreaming(question: "", photos: [photo], config: config,
                llmClient: FixtureModel(events: [.delta("partial")], expected: [input])) { _ in }
            XCTFail("Should reject a truncated stream")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "INCOMPLETE_LLM_RESPONSE") }
        XCTAssertTrue(try app.media.listActiveMedia(ownerType: "chat", ownerId: defaultChatSessionId).isEmpty)
    }

    func testInterruptedStreamDoesNotPublishPartialTurn() async throws {
        let app = try node()
        do {
            _ = try await app.chat.sendMessageStreaming(question: "问题", config: config,
                                                       llmClient: FixtureModel(events: [.delta("未完成")])) { _ in }
            XCTFail("Truncated stream must not publish")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "INCOMPLETE_LLM_RESPONSE") }
        XCTAssertTrue(try app.chat.getHistory(sessionId: defaultChatSessionId).isEmpty)
        XCTAssertNil(try ChatSessionSyncAdapter.fetchManifest(db: app.db, sid: defaultChatSessionId))
    }

    func testCancelEvenWhenCompletionIsAlreadyBuffered() async throws {
        let app = try node()
        let model = FixtureModel(events: complete)
        let localConfig = config
        let task = Task {
            try await app.chat.sendMessageStreaming(question: "问题", config: localConfig, llmClient: model) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled completion must not publish")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(try app.chat.getHistory(sessionId: defaultChatSessionId).isEmpty)
    }

    func testSuccessfulTurnKeepsSessionIdentityAndOnlySendsThatHistory() async throws {
        let app = try node()
        let a = try app.chat.createSession(name: "同名").sessionId
        let b = try app.chat.createSession(name: "同名").sessionId
        try app.chat.appendCompletedTurn(sessionId: b, sessionName: "同名", question: "别的内容", answer: "其他回答")
        try app.chat.appendCompletedTurn(sessionId: a, sessionName: "同名", question: "上一条", answer: "收到")
        let model = FixtureModel(events: complete, expected: [
            LlmMessage(role: "user", content: "上一条"),
            LlmMessage(role: "assistant", content: "收到"),
            LlmMessage(role: "user", content: "下一条"),
        ])
        let turn = try await app.chat.sendMessageStreaming(sessionId: a, question: "下一条", config: config,
                                                          llmClient: model) { _ in }
        XCTAssertEqual(turn.sessionId, a)
        XCTAssertEqual(turn.answer, "你好")
        XCTAssertEqual(turn.outputTokens, 2)
        XCTAssertEqual(try app.chat.getHistory(sessionId: a).count, 2)
        XCTAssertEqual(try app.chat.getHistory(sessionId: b).count, 1)
        XCTAssertEqual(try app.chat.listSessions().first(where: { $0.id == a })?.name, "同名")
        XCTAssertNotNil(try ChatSessionSyncAdapter.fetchManifest(db: app.db, sid: a))
    }

    func testDoNotReviveSessionDeletedDuringStream() async throws {
        let app = try node()
        let sid = try app.chat.createSession(name: "移除").sessionId
        try app.chat.appendCompletedTurn(sessionId: sid, question: "第一条", answer: "收到")
        do {
            _ = try await app.chat.sendMessageStreaming(sessionId: sid, question: "下一条", config: config,
                                                       llmClient: FixtureModel(events: complete)) { chunk in
                if chunk == "你" {
                    do { try app.chat.deleteSession(sessionId: sid) }
                    catch { XCTFail("Fixture could not delete session") }
                }
            }
            XCTFail("Must not recreate a deleted session")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "CHAT_SESSION_CHANGED") }
        XCTAssertTrue(try app.chat.getHistory(sessionId: sid).isEmpty)
        XCTAssertEqual(try ChatSessionSyncAdapter.fetchManifest(db: app.db, sid: sid)?.isDeleted, true)
    }

    func testProviderFormatsCompleteOnlyOnTerminalEvent() throws {
        var open = LlmEventDecoder(kind: .openAICompatible)
        XCTAssertNil(try open.consume(":keep-alive"))
        XCTAssertEqual(try open.consume(#"data: {"choices":[{"delta":{"content":"答"}}]}"#), .delta("答"))
        XCTAssertNil(try open.consume(#"data: {"choices":[],"usage":{"prompt_tokens":4,"completion_tokens":1}}"#))
        let done = LlmStreamEvent.completed(fullText: "答", usage: LlmUsage(inputTokens: 4, outputTokens: 1))
        XCTAssertEqual(try open.consume("data: [DONE]"), done)
        var other = LlmEventDecoder(kind: .anthropic)
        XCTAssertNil(try other.consume(#"data: {"type":"message_start","message":{"usage":{"input_tokens":4}}}"#))
        XCTAssertEqual(try other.consume(#"data: {"type":"content_block_delta","delta":{"text":"答"}}"#), .delta("答"))
        XCTAssertNil(try other.consume(#"data: {"type":"message_delta","usage":{"output_tokens":1}}"#))
        XCTAssertEqual(try other.consume(#"data: {"type":"message_stop"}"#), done)
    }

    func testProviderErrorsAreRedactedAndRequestsAreBoundToHTTPS() throws {
        var decoder = LlmEventDecoder(kind: .openAICompatible)
        for line in ["data: malformed fictional", #"data: {"error":{"message":"fictional"}}"#] {
            XCTAssertThrowsError(try decoder.consume(line)) { error in
                XCTAssertFalse(String(describing: error).contains("fictional"))
            }
        }
        for url in ["http://example.com", "https://key@example.com", "https://example.com?key=fictional"] {
            let bad = LlmProviderConfig(baseURL: url, model: "fake", apiKey: "fictional")
            XCTAssertThrowsError(try ByokLlmClient.request(config: bad, messages: []))
        }
        let req = try ByokLlmClient.request(config: config, messages: [])
        XCTAssertEqual(req.url?.absoluteString, "https://api.example.com/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fictional")
        XCTAssertNil(req.value(forHTTPHeaderField: "x-api-key"))
        let other = LlmProviderConfig(providerKind: .anthropic, baseURL: "https://api.anthropic.com",
                                      model: "fake", apiKey: "fictional")
        let anthropic = try ByokLlmClient.request(config: other, messages: [
            LlmMessage(role: "system", content: "prompt"), LlmMessage(role: "user", content: "文本"),
        ])
        XCTAssertEqual(anthropic.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertNil(anthropic.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(anthropic.value(forHTTPHeaderField: "x-api-key"), "fictional")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(anthropic.httpBody)) as? [String: Any])
        XCTAssertEqual(obj["system"] as? String, "prompt")
        XCTAssertEqual((obj["messages"] as? [[String: String]])?.count, 1)
    }
}
