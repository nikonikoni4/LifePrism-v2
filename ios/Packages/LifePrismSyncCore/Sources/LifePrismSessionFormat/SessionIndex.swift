import Foundation

/// Read-only projection of myagent JSONL v1. Keep the original bytes for sync.
/// This target is independent of the LAN verification app and its SQLite schema.
public struct SessionIndex: Sendable {
    public struct Turn: Sendable {
        public let number: Int
        public let runID: String
        public let retryOf: String?
        public let question: String
        public let reference: String?
        public let answer: String
        public let state: String
    }

    public enum Failure: Error { case invalidLog, unsupportedVersion }

    public let sessionID: String
    public let fileID: String
    public let turns: [Turn]

    private struct Event: Decodable {
        struct Extra: Decodable {
            struct Application: Decodable {
                let version: Int?
                let session_id, question, reference, run_id, retry_of, state: String?
            }
            let lifeprism: Application?
        }
        struct Payload: Decodable {
            struct Message: Decodable { let content: String? }
            let extra: Extra?
            let reason_type: String?
            let message: Message?
        }
        let type: String
        let session_id, uuid: String?
        let format_version, turn, seq: Int?
        let source_event_seqs: [Int]?
        let extra: Extra?
        let data: Payload?
    }

    public init(bytes: Data) throws {
        guard bytes.last == 10 else { throw Failure.invalidLog }
        // Split on LF bytes only. Unicode separators inside JSON strings are data.
        let decoder = JSONDecoder()
        var remaining = bytes[...]
        func readLine() throws -> Event {
            guard let end = remaining.firstIndex(of: 10) else { throw Failure.invalidLog }
            let line = remaining[..<end]
            remaining = remaining[remaining.index(after: end)...]
            return try decoder.decode(Event.self, from: line)
        }
        let meta = try readLine()
        guard meta.type == "meta_data", let id = meta.session_id,
              UUID(uuidString: id) != nil else { throw Failure.invalidLog }
        guard meta.format_version == 1, (meta.extra?.lifeprism?.version ?? 1) == 1 else {
            throw Failure.unsupportedVersion
        }
        fileID = id
        sessionID = meta.extra?.lifeprism?.session_id ?? "default"
        var expected = 1
        var start: Event?
        var prompt = "", answer = ""
        var runs = [Turn]()
        var seen = Set<String>()
        while !remaining.isEmpty {
            let event = try readLine()
            guard event.seq == expected else { throw Failure.invalidLog }
            if event.type == "text-chunk" {
                guard let numbers = event.source_event_seqs, !numbers.isEmpty else {
                    throw Failure.invalidLog
                }
                for number in numbers {
                    guard number == expected else { throw Failure.invalidLog }
                    expected += 1
                }
            } else {
                expected += 1
            }
            if event.type.hasPrefix("compaction/"), start == nil { continue }
            guard event.turn == runs.count + 1 else { throw Failure.invalidLog }
            switch event.type {
            case "turn/start":
                guard start == nil else { throw Failure.invalidLog }
                start = event
                prompt = ""
                answer = ""
            case "user/message":
                prompt = event.data?.message?.content ?? ""
            case "assistant/message":
                answer = event.data?.message?.content ?? ""
            case "turn/end":
                let input = start?.data?.extra?.lifeprism
                guard let run = input?.run_id ?? start?.uuid, seen.insert(run).inserted,
                      let reason = event.data?.reason_type,
                      let status = ["success": "completed", "error": "failed", "interrupted": "interrupted"][reason]
                else { throw Failure.invalidLog }
                let state = event.data?.extra?.lifeprism?.state ?? status
                guard state == status || (reason == "interrupted" && ["cancelled", "failed"].contains(state))
                else { throw Failure.invalidLog }
                if let parent = input?.retry_of, runs.last?.runID != parent { throw Failure.invalidLog }
                runs.append(Turn(number: runs.count + 1, runID: run, retryOf: input?.retry_of,
                                 question: input?.question ?? prompt, reference: input?.reference,
                                 answer: state == "completed" ? answer : "", state: state))
                start = nil
            default:
                guard start != nil else { throw Failure.invalidLog }
            }
        }
        guard start == nil, !runs.isEmpty else { throw Failure.invalidLog }
        turns = runs
    }
}
