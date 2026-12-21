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
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Task.checkCancellation()
                    let request = try Self.request(config: config, messages: messages)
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
                        if case .completed = event {
                            continuation.finish()
                            return
                        }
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

    static func request(config: LlmProviderConfig, messages: [LlmMessage]) throws -> URLRequest {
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
        body["messages"] = messages.filter { !anthropic || $0.role != "system" }
            .map { message -> [String: Any] in
                guard message.role == "user", !message.images.isEmpty else {
                    return ["role": message.role, "content": message.content]
                }
                var blocks: [[String: Any]] = message.images.map { data in
                    let value = data.base64EncodedString()
                    if anthropic {
                        return ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": value]]
                    }
                    return ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + value]]
                }
                blocks.append(["type": "text", "text": message.content])
                return ["role": message.role, "content": blocks]
            }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }
}

/// Only protocol completion markers can produce a completed chat turn.
struct LlmEventDecoder {
    let kind: LlmProviderKind
    private var text = ""
    private var input: Int64?
    private var output: Int64?

    init(kind: LlmProviderKind) { self.kind = kind }

    private var completed: LlmStreamEvent {
        .completed(fullText: text, usage: LlmUsage(inputTokens: input, outputTokens: output))
    }

    mutating func consume(_ rawLine: String) throws -> LlmStreamEvent? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("data:") else { return nil }
        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty { return nil }
        if kind == .openAICompatible, payload == "[DONE]" { return completed }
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
            chunk = delta?["content"] as? String
        case .anthropic:
            switch obj["type"] as? String {
            case "message_stop": return completed
            case "message_start":
                let message = obj["message"] as? [String: Any]
                let startUsage = message?["usage"] as? [String: Any]
                input = (startUsage?["input_tokens"] as? NSNumber)?.int64Value
                return nil
            case "message_delta":
                output = (usage?["output_tokens"] as? NSNumber)?.int64Value
                return nil
            case "content_block_delta":
                let delta = obj["delta"] as? [String: Any]
                chunk = delta?["text"] as? String
            default: return nil
            }
        }
        guard let chunk, !chunk.isEmpty else { return nil }
        text += chunk
        return .delta(chunk)
    }
}
