import Foundation
import LifePrismShared

private final class NoModelRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Direct BYOK LLM streaming. No Windows relay, shared cookies, redirect or raw error bodies.
public final class ByokLlmClient: LlmClientProtocol, @unchecked Sendable {
    private let session: URLSession

    public init(timeoutSeconds: TimeInterval = 60.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = max(timeoutSeconds * 4, 240)
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        self.session = URLSession(configuration: cfg, delegate: NoModelRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func streamCompletion(
        config: LlmProviderConfig,
        messages: [LlmMessage]
    ) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        streamCompletion(config: config, messages: messages, tools: [])
    }

    public func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage], tools: [LlmTool])
        -> AsyncThrowingStream<LlmStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Task.checkCancellation()
                    let request = try Self.request(config: config, messages: messages, tools: tools)
                    let (bytes, response) = try await self.session.bytes(for: request)
                    defer { bytes.task.cancel() }
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        let status = (response as? HTTPURLResponse)?.statusCode
                        if let status, [400, 413, 415, 422].contains(status), messages.contains(where: { !$0.images.isEmpty }) {
                            throw SyncCoreError.network(statusCode: status, code: "CHAT_IMAGE_REJECTED",
                                detail: "模型未接受图文请求。请确认模型支持看图，或减少图片后再试。")
                        }
                        throw Self.httpFailure(status: status)
                    }
                    var decoder = LlmEventDecoder(kind: config.providerKind)
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard let event = try decoder.consume(line) else { continue }
                        continuation.yield(event)
                        if case .delta = event { continue }
                        continuation.finish()
                        return
                    }
                    try Task.checkCancellation()
                    throw SyncCoreError.network(statusCode: nil, code: "INCOMPLETE_LLM_RESPONSE", detail: "回复中断，请重试。")
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        continuation.finish(throwing: CancellationError())
                    } else if let known = error as? SyncCoreError {
                        continuation.finish(throwing: known)
                    } else {
                        continuation.finish(throwing: Self.httpFailure(status: nil))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func httpFailure(status: Int?) -> SyncCoreError {
        let message: String
        switch status {
        case 401, 403: message = "模型服务拒绝了请求，请检查密钥和模型权限。"
        case 429: message = "请求过于频繁或额度不足，请稍后重试。"
        case 301, 302, 303, 307, 308: message = "模型地址发生跳转，请核对接口地址。"
        case nil: message = "无法连接模型服务，请检查网络。"
        default: message = "模型服务暂时无法回复，请检查配置或稍后重试。"
        }
        return .network(statusCode: status, code: "LLM_ERROR", detail: message)
    }

    static func request(config: LlmProviderConfig, messages: [LlmMessage], tools: [LlmTool] = []) throws -> URLRequest {
        let base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.contains("\\"), let parts = URLComponents(string: base),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              var url = parts.url, (1...65535).contains(parts.port ?? 443) else {
            throw SyncCoreError.validation(code: "INVALID_LLM_URL", detail: "请检查模型服务的 HTTPS 地址。")
        }
        guard !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !config.apiKey.isEmpty, config.apiKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SyncCoreError.validation(code: "INVALID_LLM_CONFIG", detail: "请先填写模型和密钥。")
        }
        let anthropic = config.providerKind == .anthropic
        if anthropic && host.lowercased() == "api.anthropic.com" && ["", "/"].contains(url.path) {
            url.appendPathComponent("v1")
        }
        let suffix = anthropic ? "messages" : "chat/completions"
        if !url.path.hasSuffix("/" + suffix) { url.appendPathComponent(suffix) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        var body: [String: Any] = ["model": config.model, "stream": true]
        if anthropic {
            req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["max_tokens"] = 4096
            let system = messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n")
            if !system.isEmpty { body["system"] = system }
        } else {
            req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
            body["stream_options"] = ["include_usage": true]
        }
        if !tools.isEmpty {
            body["tools"] = try tools.map { tool -> [String: Any] in
                let schema = try JSONSerialization.jsonObject(with: tool.schema)
                let function: [String: Any] = [
                    "name": tool.name, "description": tool.description,
                    anthropic ? "input_schema" : "parameters": schema,
                ]
                return anthropic ? function : ["type": "function", "function": function]
            }
        }
        body["messages"] = Self.encode(messages, anthropic: anthropic)
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    private typealias Object = [String: Any]

    private static func encode(_ messages: [LlmMessage], anthropic: Bool) -> [Object] {
        var rows = [Object]()
        for message in messages where !anthropic || message.role != "system" {
            var role = message.role
            var blocks: [Object] = message.images.map { image in
                let value = image.base64EncodedString()
                if anthropic {
                    return ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": value]]
                }
                return ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + value]]
            }
            if !message.content.isEmpty { blocks.append(["type": "text", "text": message.content]) }
            if !anthropic {
                var row: Object = ["role": role, "content": message.content]
                if !message.images.isEmpty { row["content"] = blocks }
                if let id = message.toolCallID { row["tool_call_id"] = id }
                if let calls = message.toolCalls {
                    row["tool_calls"] = calls.map { call -> Object in
                        ["type": "function", "id": call.id, "function": ["name": call.name, "arguments": call.arguments]]
                    }
                    row["reasoning_content"] = message.reasoning
                }
                rows.append(row)
                continue
            }
            if let id = message.toolCallID {
                role = "user"
                blocks = [["type": "tool_result", "tool_use_id": id, "content": message.content]]
            }
            for call in message.toolCalls ?? [] {
                let input = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? Object
                blocks.append(["type": "tool_use", "id": call.id, "name": call.name, "input": input ?? [:]])
            }
            if rows.last?["role"] as? String == role {
                let old = rows.removeLast()["content"]
                let previous = old as? [Object] ?? [["type": "text", "text": old as? String ?? ""]]
                blocks = previous + blocks
            }
            if blocks.count == 1, let text = blocks[0]["text"] as? String {
                rows.append(["role": role, "content": text])
            } else if !blocks.isEmpty {
                rows.append(["role": role, "content": blocks])
            }
        }
        return rows
    }
}

/// Only protocol completion markers can produce a completed chat turn.
struct LlmEventDecoder {
    let kind: LlmProviderKind
    private var text = ""
    private var input: Int64?
    private var output: Int64?

    init(kind: LlmProviderKind) { self.kind = kind }

    private struct Call {
        var id = ""
        var name = ""
        var args = ""
    }
    private var calls = [Int: Call]()
    private var reasoning = ""
    private var finish: String?
    private var invalid: SyncCoreError {
        .network(statusCode: nil, code: "LLM_STREAM_ERROR", detail: "模型回复未完整结束，请重试。")
    }

    private func completed() throws -> LlmStreamEvent {
        let usage = LlmUsage(inputTokens: input, outputTokens: output)
        if calls.isEmpty {
            guard finish == nil || ["stop", "end_turn", "stop_sequence"].contains(finish ?? "") else { throw invalid }
            return .completed(fullText: text, usage: usage)
        }
        guard finish == (kind == .anthropic ? "tool_use" : "tool_calls") else { throw invalid }
        var ids = Set<String>()
        let result = try calls.sorted { $0.key < $1.key }.map { _, call -> LlmToolCall in
            guard !call.id.isEmpty, !call.name.isEmpty, ids.insert(call.id).inserted,
                  call.id.utf8.count <= 256, call.name.utf8.count <= 128 else { throw invalid }
            return LlmToolCall(id: call.id, name: call.name, arguments: call.args.isEmpty ? "{}" : call.args)
        }
        return .toolCalls(text: text, calls: result, reasoning: reasoning.isEmpty ? nil : reasoning, usage: usage)
    }

    mutating func consume(_ rawLine: String) throws -> LlmStreamEvent? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("data:") else { return nil }
        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty { return nil }
        if kind == .openAICompatible, payload == "[DONE]" { return try completed() }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
              obj["error"] == nil, obj["type"] as? String != "error" else {
            throw SyncCoreError.network(statusCode: nil, code: "LLM_STREAM_ERROR", detail: "模型回复异常，请重试。")
        }
        let usage = obj["usage"] as? [String: Any]
        let chunk: String?
        switch kind {
        case .openAICompatible:
            if let tokens = usage?["prompt_tokens"] as? NSNumber { input = tokens.int64Value }
            if let tokens = usage?["completion_tokens"] as? NSNumber { output = tokens.int64Value }
            let choices = obj["choices"] as? [[String: Any]]
            let delta = choices?.first?["delta"] as? [String: Any]
            if let reason = choices?.first?["finish_reason"] as? String { finish = reason }
            reasoning += delta?["reasoning_content"] as? String ?? ""
            for item in delta?["tool_calls"] as? [[String: Any]] ?? [] {
                guard let index = item["index"] as? Int, (0..<64).contains(index) else { throw invalid }
                if let id = item["id"] as? String { calls[index, default: Call()].id = id }
                if let fn = item["function"] as? [String: Any] {
                    calls[index, default: Call()].name += fn["name"] as? String ?? ""
                    calls[index, default: Call()].args += fn["arguments"] as? String ?? ""
                }
            }
            chunk = delta?["content"] as? String
        case .anthropic:
            switch obj["type"] as? String {
            case "message_stop": return try completed()
            case "message_start":
                let message = obj["message"] as? [String: Any]
                let startUsage = message?["usage"] as? [String: Any]
                input = (startUsage?["input_tokens"] as? NSNumber)?.int64Value
                return nil
            case "content_block_start":
                if let block = obj["content_block"] as? [String: Any], block["type"] as? String == "tool_use" {
                    guard let index = obj["index"] as? Int, calls.count < 64, calls[index] == nil,
                          let id = block["id"] as? String, let name = block["name"] as? String else { throw invalid }
                    var call = Call(id: id, name: name)
                    if let input = block["input"] as? [String: Any], !input.isEmpty {
                        call.args = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
                    }
                    calls[index] = call
                }
                return nil
            case "message_delta":
                finish = (obj["delta"] as? [String: Any])?["stop_reason"] as? String
                output = (usage?["output_tokens"] as? NSNumber)?.int64Value
                return nil
            case "content_block_delta":
                let delta = obj["delta"] as? [String: Any]
                if let part = delta?["partial_json"] as? String {
                    guard let index = obj["index"] as? Int, calls[index] != nil else { throw invalid }
                    calls[index]?.args += part
                }
                chunk = delta?["text"] as? String
            default: return nil
            }
        }
        guard let chunk, !chunk.isEmpty else { return nil }
        text += chunk
        return .delta(chunk)
    }
}
