@testable import ChatContext
import ActivityContext
import Foundation
@testable import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import RecordsContext
import XCTest

private struct ScriptAgent: LlmClientProtocol {
    var interruptAfterWrite = false
    func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage]) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        XCTFail("Tools missing")
        return AsyncThrowingStream { $0.finish() }
    }

    func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage], tools: [LlmTool])
        -> AsyncThrowingStream<LlmStreamEvent, Error> {
        XCTAssertTrue(tools.contains { $0.name == "write_diary" })
        let step = messages.reversed().prefix { $0.role != "user" }.filter { $0.role == "tool" }.count
        let usage = LlmUsage(inputTokens: 4, outputTokens: 2)
        return AsyncThrowingStream { stream in
            switch step {
            case 0:
                let write = LlmToolCall(id: "a", name: "write_diary",
                                        arguments: #"{"action":"append","date":"2026-01-02","content_md":"上午读书。"}"#)
                stream.yield(.toolCalls(text: "记录中", calls: [write], reasoning: "private-reasoning", usage: usage))
            case 1:
                XCTAssertTrue(messages.last?.content.contains("saved") == true)
                XCTAssertEqual(messages.dropLast().last?.reasoning, "private-reasoning")
                if interruptAfterWrite {
                    stream.finish()
                    return
                }
                let search = LlmToolCall(id: "b", name: "search_records", arguments: #"{"keyword":"读书"}"#)
                stream.yield(.toolCalls(text: "", calls: [search], reasoning: nil, usage: usage))
            default:
                XCTAssertEqual(step, 2)
                XCTAssertTrue(messages.last?.content.contains("上午读书") == true)
                stream.yield(.completed(fullText: "已保存", usage: usage))
            }
            stream.finish()
        }
    }
}

final class AgentToolsTests: XCTestCase {
    private func node() throws -> AppContainer {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lp-agent-\(UUID().uuidString)")
        let app = try AppContainer(paths: LifePrismDataPaths(rootURL: root, excludeFromBackup: false),
                                   credentialStore: InMemoryCredentialStore(), runRecovery: false)
        addTeardownBlock {
            app.close()
            try FileManager.default.removeItem(at: root)
        }
        return app
    }

    private func invoke(_ tools: [ChatTool], _ name: String, _ args: [String: Any]) throws -> [String: Any] {
        let tool = try XCTUnwrap(tools.first { $0.definition.name == name })
        let text = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        let result = try tool.execute(LlmToolCall(id: "a", name: name, arguments: text))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
    }

    private func cards(_ app: AppContainer, _ results: [(String, [String: Any])]) throws -> [ChatRecordCard] {
        let exchanges = try results.enumerated().map { index, pair -> ToolExchange in
            let call = LlmToolCall(id: String(index), name: pair.0, arguments: "{}")
            let text = String(decoding: try JSONSerialization.data(withJSONObject: pair.1), as: UTF8.self)
            return ToolExchange(assistant: LlmMessage(role: "assistant", content: "", toolCalls: [call]),
                                results: [LlmMessage(role: "tool", content: text, toolCallID: call.id)])
        }
        let turn = try app.chat.appendCompletedTurn(question: "查询", answer: "示例", exchanges: exchanges)
        let history = try app.chat.toolActivity(sessionId: "default")
        return try app.agentTools.recordCards(for: history)[turn.currentRunId] ?? []
    }

    func testRecordCardsUseOnlySuccessfulPairedTargetsAndRecheckOnTap() throws {
        let app = try node()
        let tools = try app.agentTools.tools(session: "default", run: "card")
        let day = "2026-01-02"
        let diary = try invoke(tools, "write_diary", ["action": "append", "date": day, "content_md": "今天散步半小时"])
        let token = try XCTUnwrap(diary["ref"] as? String)
        let mood = try invoke(tools, "write_mood", ["action": "create", "score": 80, "mood_words": ["平静"]])
        let query = try invoke(tools, "query_mood", [:])
        let edited = try invoke(tools, "write_diary", ["action": "edit", "ref": token, "old_text": "半小时", "new_text": "四十分钟"])
        let items = try cards(app, [("write_diary", diary), ("write_mood", mood), ("query_mood", query), ("write_diary", edited)])
        XCTAssertEqual(items.map(\.id.kind), [.diary, .mood])
        let first = try XCTUnwrap(items.first)
        XCTAssertEqual(first.subtitle, "今天散步四十分钟")
        XCTAssertEqual(items.last?.title, "心情 · 平静")
        let remote = ["day": day, "ref": "diary:\(day):0123456789abcdef", "source": "diary"]
        let lookup = try cards(app, [("search_records", ["items": [remote, remote]])])
        XCTAssertEqual(lookup, [first])
        let failures = ["error", "cancelled", "pending", "conflict"].map {
            ("write_diary", ["ref": token, "day": day, "status": $0] as [String: Any])
        }
        XCTAssertTrue(try cards(app, failures + [
            ("write_mood", diary), ("query_activity", ["items": [remote]]), ("query_mood", ["groups": [remote]]),
            ("agent_read_file", remote), ("get_record", ["ref": "diary:bad", "source": "diary", "day": day])
        ]).isEmpty)
        var modes = AgentTools.defaults
        modes["mood"] = .off
        try app.agentTools.setAccess(modes)
        let second = try XCTUnwrap(items.last)
        XCTAssertNil(try app.agentTools.recordDetail(for: second.id))
        XCTAssertTrue(try cards(app, [("query_mood", query)]).isEmpty)
        let snapshot = try app.diary.getDiarySnapshot(date: day)
        try app.diary.deleteDiary(date: day, expected: snapshot.toExpectedVersion())
        XCTAssertNil(try app.agentTools.recordDetail(for: first.id))
        XCTAssertTrue(try cards(app, [("write_diary", diary)]).isEmpty)
    }

    func testAgentLoopProducesPortableHistoryAndDoesNotExecuteItAgain() async throws {
        let app = try node()
        let config = LlmProviderConfig(baseURL: "https://example.org", model: "test", apiKey: "test")
        let turn = try await app.chat.sendMessageStreaming(question: "请帮我记录", config: config, llmClient: ScriptAgent()) { _ in }
        XCTAssertEqual(turn.answer, "已保存")
        XCTAssertEqual(turn.inputTokens, 12)
        let trace = try XCTUnwrap(app.chat.listSessions().first?.traceId)
        let data = try Data(contentsOf: app.chat.files.liveFileURL(traceId: trace))
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("private-reasoning") || json.contains("<environment>"))
        XCTAssertEqual(try SessionJournal.parseProjection(bytes: data).runs.first?.answer, "已保存")
        let steps = try XCTUnwrap(app.chat.toolActivity(sessionId: "default")[turn.currentRunId])
        XCTAssertEqual(steps.map(\.name), ["write_diary", "search_records"])
        XCTAssertEqual(steps.map(\.outcome), [.saved, .returned])
        let links = try app.agentTools.recordCards(for: [turn.currentRunId: steps])
        XCTAssertEqual(links[turn.currentRunId]?.map(\.id.key), ["2026-01-02"])
        let replay = ReplayAgent()
        _ = try await app.chat.sendMessageStreaming(question: "继续", config: config, llmClient: replay) { _ in }
        XCTAssertEqual(try app.diary.getDiary(date: "2026-01-02")?.contentMd, "上午读书。")
        XCTAssertEqual(try app.agentTools.actions(session: "default").count, 1)
    }

    func testRetryAfterToolCommitDeduplicatesWritesAndCompletedResponses() async throws {
        let app = try node()
        let config = LlmProviderConfig(baseURL: "https://example.org", model: "test", apiKey: "test")
        let request = UUID()
        do {
            _ = try await app.chat.sendMessageStreaming(question: "记录", config: config,
                llmClient: ScriptAgent(interruptAfterWrite: true), requestID: request) { _ in }
            XCTFail("Follow-up did not finish")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "INCOMPLETE_LLM_RESPONSE") }
        XCTAssertTrue(try app.chat.getHistory(sessionId: "default").isEmpty)
        for _ in 0..<2 {
            _ = try await app.chat.sendMessageStreaming(question: "记录", config: config,
                llmClient: ScriptAgent(), requestID: request) { _ in }
        }
        XCTAssertEqual(try app.diary.getDiary(date: "2026-01-02")?.contentMd, "上午读书。")
        XCTAssertEqual(try app.chat.getHistory(sessionId: "default").count, 1)
    }

    func testSwiftWriterMatchesTheToolJournalResumedByWindows() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let expected = try Data(contentsOf: root.appendingPathComponent("contracts/fixtures/chat_ios_tools_v1.jsonl"))
        let stamp = "2026-12-20T02:04:05.000000Z"
        let call = LlmToolCall(id: "a", name: "write_diary",
                               arguments: #"{"action":"append","date":"2026-12-20","content_md":"读书"}"#)
        let exchange = ToolExchange(assistant: LlmMessage(role: "assistant", content: "", toolCalls: [call]),
                                    results: [LlmMessage(role: "tool", content: #"{"status":"saved"}"#, toolCallID: "a")])
        let data = try SessionJournal.appendCompletedTurn(existingBytes: nil, sessionId: "default",
            traceId: "96000000-0000-4000-8000-000000000000", name: "示例", runId: "ios-demo",
            question: "请记录", reference: "读书", answer: "已记录。", startedAt: stamp, answerAt: stamp, endedAt: stamp,
            exchanges: [exchange])
        func rows(_ bytes: Data) throws -> [NSDictionary] {
            try bytes.split(separator: 10).map {
                var row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
                row.removeValue(forKey: "uuid")
                return row as NSDictionary
            }
        }
        XCTAssertEqual(try rows(data), try rows(expected))
    }

    func testDiaryEditsIdempotencyAndLocalReferences() throws {
        let app = try node()
        let tools = try app.agentTools.tools(session: "default", run: "r1")
        let args = ["action": "append", "date": "2026-01-01", "content_md": "昨天慢跑，今天读书。"]
        let first = try invoke(tools, "write_diary", args)
        let token = try XCTUnwrap(first["ref"] as? String)
        XCTAssertEqual(try invoke(tools, "write_diary", args)["ref"] as? String, token)
        let edit = ["action": "edit", "ref": token, "old_text": "慢跑", "new_text": "散步"]
        var whole = edit
        whole["old_text"] = args["content_md"]
        XCTAssertEqual(try invoke(tools, "write_diary", whole)["status"] as? String, "error")
        XCTAssertEqual(try invoke(tools, "write_diary", edit)["status"] as? String, "saved")
        let next = try app.agentTools.tools(session: "default", run: "r2")
        XCTAssertEqual(try invoke(next, "write_diary", edit)["status"] as? String, "error")
        XCTAssertEqual(try app.diary.getDiary(date: "2026-01-01")?.contentMd, "昨天散步，今天读书。")
        let peer = try node()
        let other = try peer.agentTools.tools(session: "default", run: "r1")
        _ = try invoke(other, "write_diary", args)
        XCTAssertEqual(try invoke(other, "write_diary", edit)["status"] as? String, "error")
    }

    func testHistoricalReceiptsCannotAuthorizeLocalChanges() throws {
        let app = try node()
        let replies = [#"{"status":"pending","action_id":"peer-id"}"#, #"{"status":"error","error":"private"}"#]
        let exchanges = replies.enumerated().map { index, text in
            let call = LlmToolCall(id: String(index), name: "write_diary", arguments: "{}")
            return ToolExchange(assistant: LlmMessage(role: "assistant", content: "", toolCalls: [call]),
                                results: [LlmMessage(role: "tool", content: text, toolCallID: call.id)])
        }
        let turn = try app.chat.appendCompletedTurn(question: "示例", answer: "示例", exchanges: exchanges)
        let activity = try XCTUnwrap(app.chat.toolActivity(sessionId: "default")[turn.currentRunId])
        XCTAssertEqual(activity.map(\.outcome), [.pending, .error])
        let other = try app.chat.createSession(name: "其他会话")
        XCTAssertTrue(try app.chat.toolActivity(sessionId: other.sessionId).isEmpty)
        XCTAssertTrue(try app.agentTools.actions(session: "default").isEmpty)
        XCTAssertThrowsError(try app.agentTools.decide(session: "default", id: "peer-id", approve: true))
    }

    func testSettingsSaveIsAtomicAcrossSharedTextAndLocalAccess() throws {
        let app = try node()
        let tools = app.agentTools
        var modes = AgentTools.defaults
        modes["diary"] = .confirm
        let saved = try tools.saveSettings(text: "简单回答", expectedRevision: 0, access: modes)
        XCTAssertEqual(try tools.access(), modes)
        XCTAssertThrowsError(try tools.saveSettings(text: "旧版本", expectedRevision: 0, access: AgentTools.defaults))
        XCTAssertEqual(try tools.access(), modes)
        modes["activity"] = .direct
        XCTAssertThrowsError(try tools.saveSettings(text: "不应提交", expectedRevision: saved.revision, access: modes))
        XCTAssertEqual(try tools.documents.current(), saved)
        XCTAssertEqual(try tools.access()["activity"], .read)
    }

    func testAccessIsRecheckedAndPendingWritesStayLocal() throws {
        let app = try node()
        var access = AgentTools.defaults
        access["diary"] = .confirm
        access["mood"] = .off
        try app.agentTools.setAccess(access)
        let tools = try app.agentTools.tools(session: "default", run: "r")
        XCTAssertFalse(tools.contains { $0.definition.name == "query_mood" })
        access["mood"] = .direct
        access["diary"] = .direct
        try app.agentTools.setAccess(access)
        let args = ["action": "append", "date": "2026-01-01", "content_md": "示例"]
        let result = try invoke(tools, "write_diary", args)
        let id = try XCTUnwrap(result["action_id"] as? String)
        XCTAssertNil(try app.diary.getDiary(date: "2026-01-01"))
        XCTAssertThrowsError(try app.agentTools.decide(session: "default", id: id, approve: true))
        try app.chat.appendCompletedTurn(question: "示例", answer: "待确认", runId: "r")
        XCTAssertEqual(try app.agentTools.decide(session: "default", id: id, approve: true), "saved")
        XCTAssertThrowsError(try app.agentTools.decide(session: "default", id: id, approve: true))
        let current = try app.agentTools.tools(session: "default", run: "r2")
        access["diary"] = .off
        try app.agentTools.setAccess(access)
        XCTAssertEqual(try invoke(current, "write_diary", args)["status"] as? String, "error")
        XCTAssertEqual(try invoke(current, "search_records", ["keyword":"示例"])["total"] as? Int, 0)
        XCTAssertEqual(try app.diary.getDiary(date: "2026-01-01")?.contentMd, "示例")
    }

    func testDocumentToolsOperateOnOnePathAndOnlyAffectSubsequentPrompts() throws {
        let app = try node()
        let tools = try app.agentTools.tools(session: "default", run: "r")
        XCTAssertEqual(tools.count, 13)
        XCTAssertFalse(tools.contains { $0.definition.name == "agent_list_files" })
        let write = ["path": "AGENTS.md", "content": "先给结论。"]
        XCTAssertEqual(try invoke(tools, "agent_write_file", write)["status"] as? String, "saved")
        XCTAssertEqual(try invoke(tools, "agent_read_file", ["path": "../notes.md"])["status"] as? String, "error")
        let next = try app.agentTools.tools(session: "default", run: "r2")
        XCTAssertEqual(try invoke(next, "agent_read_file", ["path": "AGENTS.md"])["content"] as? String, write["content"])
        let edit = ["path": "AGENTS.md", "old_text": "结论", "new_text": "摘要"]
        XCTAssertEqual(try invoke(next, "agent_edit_file", edit)["status"] as? String, "saved")
        XCTAssertEqual(try app.agentTools.reminder(session: "default"), "先给摘要。")
        XCTAssertEqual(try invoke(next, "agent_write_file", write)["status"] as? String, "error")
        var modes = AgentTools.defaults
        modes["agents"] = .read
        try app.agentTools.setAccess(modes)
        let readOnly = try app.agentTools.tools(session: "default", run: "r3")
        XCTAssertEqual(readOnly.map(\.definition.name).filter { $0.hasPrefix("agent_") }, ["agent_read_file"])
        XCTAssertFalse(readOnly.flatMap(\.promptFiles).contains("ios/agents_md_write"))
        XCTAssertTrue(tools.flatMap(\.promptFiles).contains("ios/agents_md_write"))
        for kind in LlmProviderKind.allCases {
            let config = LlmProviderConfig(providerKind: kind, baseURL: "https://example.org", model: "test", apiKey: "test")
            let request = try ByokLlmClient.request(config: config, messages: [], tools: readOnly.map(\.definition))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let encoded = try XCTUnwrap(body["tools"] as? [[String: Any]])
            let definitions = kind == .anthropic ? encoded : encoded.compactMap { $0["function"] as? [String: Any] }
            XCTAssertEqual(definitions.compactMap { $0["name"] as? String }, readOnly.map(\.definition.name))
            let schemaKey = kind == .anthropic ? "input_schema" : "parameters"
            XCTAssertTrue(definitions.allSatisfy { $0[schemaKey] is [String: Any] })
        }
    }

    func testCancelledAndStalePreviewsNeverWrite() throws {
        let app = try node()
        var modes = AgentTools.defaults
        modes["diary"] = .confirm
        try app.agentTools.setAccess(modes)
        let tools = try app.agentTools.tools(session: "default", run: "test-pending")
        let day = "2026-01-05"
        let result = try invoke(tools, "write_diary", ["date": day, "action": "append", "content_md": "待确认"])
        let second = try invoke(tools, "write_diary", ["date": day, "action": "append", "content_md": "取消"])
        try app.chat.appendCompletedTurn(question: "示例", answer: "请确认", runId: "test-pending")
        let one = try XCTUnwrap(result["action_id"] as? String)
        let two = try XCTUnwrap(second["action_id"] as? String)
        let snap = try app.diary.getDiarySnapshot(date: day)
        _ = try app.diary.saveDiary(date: day, contentMd: "手动保存", expected: snap.toExpectedVersion())
        XCTAssertEqual(try app.agentTools.decide(session: "default", id: one, approve: true), "conflict")
        XCTAssertEqual(try app.agentTools.decide(session: "default", id: two, approve: false), "cancelled")
        XCTAssertEqual(try app.diary.getDiary(date: day)?.contentMd, "手动保存")
    }

    func testRecordTypesActivityAndCommitmentsUseLocalData() throws {
        let app = try node()
        let ts = formatUtcMicros(app.db.clock.nowUtcMicros())
        try app.db.inTransaction {
            let field = try RecordField(fieldKey: "pages", displayName: "页数", kind: .integer, unit: "页", active: true, highlight: true)
            let type = try CustomRecordType(id: "books", name: "读书", description: "", icon: "BookOpen", color: "#2B4C6F",
                sourceKind: .manual, archived: false, sortOrder: 1, fields: [field], createdAt: ts, updatedAt: ts,
                updatedBy: app.instanceId, syncSeq: app.db.nextSyncSeq())
            try app.records.repo.upsertType(type)
            try app.activity.repo.upsertWindowActivity(try WindowActivity(
                id: "act-1", app: "Code.exe", title: "例子", startedAt: "2026-12-20T07:00:00.000000Z",
                endedAt: "2026-12-20T07:45:00.000000Z", createdAt: ts, updatedAt: ts, updatedBy: app.instanceId,
                syncSeq: app.db.nextSyncSeq()))
        }
        _ = try app.commitments.createCommitment(content: "早睡", valueLabel: "健康")
        let tools = try app.agentTools.tools(session: "default", run: "r")
        let options = try invoke(tools, "list_options", ["kind": "record_types"])
        let type = try XCTUnwrap((options["items"] as? [[String: Any]])?.first?["type_ref"] as? String)
        let saved = try invoke(tools, "write_custom_record", ["action": "create", "type_ref": type, "fields": ["pages": 42]])
        let token = try XCTUnwrap(saved["ref"] as? String)
        let changed = try invoke(tools, "write_custom_record", ["action": "update", "ref": token, "patch": ["content_md": "笔记"]])
        let detail = try invoke(tools, "get_record", ["ref": try XCTUnwrap(changed["ref"] as? String)])
        XCTAssertEqual(detail["text"] as? String, "笔记")
        let result = try invoke(tools, "query_custom_records", ["type_ref": type, "metrics": [["op": "sum", "field": "pages"]]])
        let stats = try XCTUnwrap((result["groups"] as? [[String: Any]])?.first)
        XCTAssertEqual((stats["sum_pages"] as? [String: Any])?["value"] as? Int, 42)
        let activity = try invoke(tools, "query_activity", ["start_date": "2026-12-19", "end_date": "2026-12-21",
                                                             "app": "code.exe", "metrics": ["sum_seconds"]])
        let stats2 = try XCTUnwrap((activity["groups"] as? [[String: Any]])?.first)
        XCTAssertEqual((stats2["sum_seconds"] as? [String: Any])?["value"] as? Int, 2700)
        let values = try invoke(tools, "query_values_and_commitments", ["scope": "commitments", "value_label": "健康"])
        XCTAssertEqual(values["total"] as? Int, 1)
        let value = try app.values.createValue(keyword: "好奇", essence: "多问问题")
        let core = try invoke(tools, "query_values_and_commitments", ["scope": "values", "value_label": value.keyword])
        let events = try invoke(tools, "query_activity", ["start_date": "2026-12-19", "end_date": "2026-12-21"])
        let items = try cards(app, [
            ("write_custom_record", saved), ("get_record", detail), ("query_activity", events),
            ("query_values_and_commitments", values), ("query_values_and_commitments", core)
        ])
        XCTAssertEqual(items.map(\.id.kind), [.custom, .activity, .commitment, .values])
        let custom = try XCTUnwrap(items.first)
        XCTAssertEqual(try app.agentTools.recordDetail(for: custom.id)?.body, "页数 · 42页\n\n笔记")
        XCTAssertEqual(items.last?.id.key, value.id)
        XCTAssertTrue(try cards(app, [("query_activity", activity), ("query_custom_records", result)]).isEmpty)
    }

    func testMoodQueriesAggregateBeforePaginationAndValidateParameters() throws {
        let app = try node()
        let tools = try app.agentTools.tools(session: "default", run: "r")
        for score in [40, 80] {
            let item = try invoke(tools, "write_mood", ["action": "create", "score": score, "mood_words": ["平静"]])
            XCTAssertEqual(item["status"] as? String, "saved")
        }
        let stats = try invoke(tools, "query_mood", ["metrics": ["avg_score"], "group_by": ["word"], "limit": 1])
        let group = try XCTUnwrap((stats["groups"] as? [[String: Any]])?.first)
        XCTAssertEqual(group["count"] as? Int, 2)
        XCTAssertEqual((group["avg_score"] as? [String: Any])?["value"] as? Double, 60)
        XCTAssertEqual(try invoke(tools, "write_mood", ["action": "create", "score": true])["status"] as? String, "error")
        XCTAssertEqual(try invoke(tools, "query_mood", ["limit": 0])["status"] as? String, "error")
    }
}

private struct ReplayAgent: LlmClientProtocol {
    func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage]) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "tool", "assistant", "tool", "assistant", "user"])
        XCTAssertEqual(messages.compactMap(\.toolCallID), ["a", "b"])
        XCTAssertTrue(messages.compactMap(\.reasoning).isEmpty)
        return AsyncThrowingStream { stream in
            stream.yield(.completed(fullText: "收到", usage: LlmUsage()))
            stream.finish()
        }
    }
}
