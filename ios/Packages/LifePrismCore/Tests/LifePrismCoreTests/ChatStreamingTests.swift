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
        if let expected { XCTAssertEqual(messages, expected) }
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
