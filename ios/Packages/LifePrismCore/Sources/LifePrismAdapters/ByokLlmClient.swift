import Foundation
import LifePrismShared

/// Direct BYOK LLM streaming client supporting OpenAI-compatible (`/chat/completions`)
/// and Anthropic (`/messages`) SSE APIs. Never touches Windows or cloud business servers.
public final class ByokLlmClient: LlmClientProtocol, @unchecked Sendable {
    private let session: URLSession

    public init(timeoutSeconds: TimeInterval = 60.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = max(timeoutSeconds * 4, 240)
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg)
    }

    public func streamCompletion(
        config: LlmProviderConfig,
        messages: [LlmMessage]
    ) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    switch config.providerKind {
                    case .openAICompatible:
                        try await self.streamOpenAI(config: config, messages: messages, continuation: continuation)
                    case .anthropic:
                        try await self.streamAnthropic(config: config, messages: messages, continuation: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func streamOpenAI(
        config: LlmProviderConfig,
        messages: [LlmMessage],
        continuation: AsyncThrowingStream<LlmStreamEvent, Error>.Continuation
    ) async throws {
        let trimmedBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        let endpointStr = stripped.hasSuffix("/chat/completions") ? stripped : "\(stripped)/chat/completions"
        guard let url = URL(string: endpointStr) else {
            throw SyncCoreError.validation(code: "INVALID_LLM_URL", detail: "Invalid OpenAI-compatible base URL '\(config.baseURL)'")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")

        let bodyObj: [String: Any] = [
            "model": config.model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw SyncCoreError.network(statusCode: nil, code: "LLM_ERROR", detail: "Non-HTTP response from LLM endpoint")
        }
        guard (200..<300).contains(http.statusCode) else {
            var errBody = ""
            for try await line in bytes.lines {
                errBody += line
                if errBody.count > 512 { break }
            }
            throw SyncCoreError.network(
                statusCode: http.statusCode,
                code: "LLM_HTTP_\(http.statusCode)",
                detail: errBody.isEmpty ? "HTTP \(http.statusCode)" : errBody
            )
        }

        var fullText = ""
        var inTokens: Int64? = nil
        var outTokens: Int64? = nil

        for try await rawLine in bytes.lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }

            if let usage = obj["usage"] as? [String: Any] {
                if let pt = usage["prompt_tokens"] as? NSNumber { inTokens = pt.int64Value }
                if let ct = usage["completion_tokens"] as? NSNumber { outTokens = ct.int64Value }
            }
            if let choices = obj["choices"] as? [[String: Any]],
               let first = choices.first,
               let delta = first["delta"] as? [String: Any],
               let content = delta["content"] as? String,
               !content.isEmpty
            {
                fullText += content
                continuation.yield(.delta(content))
            }
        }
        continuation.yield(.completed(fullText: fullText, usage: LlmUsage(inputTokens: inTokens, outputTokens: outTokens)))
    }

    private func streamAnthropic(
        config: LlmProviderConfig,
        messages: [LlmMessage],
        continuation: AsyncThrowingStream<LlmStreamEvent, Error>.Continuation
    ) async throws {
        let trimmedBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        let endpointStr = stripped.hasSuffix("/messages") ? stripped : "\(stripped)/messages"
        guard let url = URL(string: endpointStr) else {
            throw SyncCoreError.validation(code: "INVALID_LLM_URL", detail: "Invalid Anthropic base URL '\(config.baseURL)'")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let systemText = messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n")
        let chatMsgs = messages.filter { $0.role != "system" }.map { ["role": $0.role, "content": $0.content] }
        var bodyObj: [String: Any] = [
            "model": config.model,
            "max_tokens": 4096,
            "stream": true,
            "messages": chatMsgs,
        ]
        if !systemText.isEmpty {
            bodyObj["system"] = systemText
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw SyncCoreError.network(statusCode: nil, code: "LLM_ERROR", detail: "Non-HTTP response from Anthropic endpoint")
        }
        guard (200..<300).contains(http.statusCode) else {
            var errBody = ""
            for try await line in bytes.lines {
                errBody += line
                if errBody.count > 512 { break }
            }
            throw SyncCoreError.network(
                statusCode: http.statusCode,
                code: "LLM_HTTP_\(http.statusCode)",
                detail: errBody.isEmpty ? "HTTP \(http.statusCode)" : errBody
            )
        }

        var fullText = ""
        var inTokens: Int64? = nil
        var outTokens: Int64? = nil

        for try await rawLine in bytes.lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let eventType = obj["type"] as? String
            else { continue }

            if eventType == "message_start",
               let msg = obj["message"] as? [String: Any],
               let usage = msg["usage"] as? [String: Any],
               let it = usage["input_tokens"] as? NSNumber
            {
                inTokens = it.int64Value
            } else if eventType == "message_delta",
                      let usage = obj["usage"] as? [String: Any],
                      let ot = usage["output_tokens"] as? NSNumber
            {
                outTokens = ot.int64Value
            } else if eventType == "content_block_delta",
                      let delta = obj["delta"] as? [String: Any],
                      let text = delta["text"] as? String,
                      !text.isEmpty
            {
                fullText += text
                continuation.yield(.delta(text))
            }
        }
        continuation.yield(.completed(fullText: fullText, usage: LlmUsage(inputTokens: inTokens, outputTokens: outTokens)))
    }
}
