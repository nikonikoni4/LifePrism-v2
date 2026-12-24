import DiaryContext
import Foundation
import LifePrismInfra
import LifePrismShared
import MoodContext
import RecordsContext

public struct AgentAction: Sendable, Identifiable {
    public let id: String
    public let run: String
    public let name: String
    public let status: String
    public let preview: String
}

struct AgentChange: Error {
    let baseline: String
    let preview: String
    let token: String
    let day: String
    var unchanged = false

    func receipt() throws -> String {
        try toolJSON(["status": unchanged ? "unchanged" : "saved", "ref": token, "day": day])
    }
}

extension AgentTools {
    public func actions(session: String) throws -> [AgentAction] {
        try db.queryAll("""
            SELECT a.id,a.run_id,a.name,a.status,a.preview FROM chat_tool_actions a
            JOIN chat_turns t ON a.session_id=t.session_id AND a.run_id=t.current_run
            WHERE a.session_id=? ORDER BY a.rowid
            """, params: [.text(session)]) {
                AgentAction(id: $0.text(0), run: $0.text(1), name: $0.text(2), status: $0.text(3), preview: $0.text(4))
            }
    }

    @discardableResult
    public func decide(session: String, id: String, approve: Bool) throws -> String {
        try db.inTransaction {
            guard let row = try db.queryOne("""
                SELECT a.name,a.source,a.args,a.baseline FROM chat_tool_actions a
                JOIN chat_turns t ON t.session_id=a.session_id AND t.current_run=a.run_id
                JOIN chat_runs r ON r.id=a.run_id AND r.state='completed'
                WHERE a.session_id=? AND a.id=? AND a.status='pending'
                """, params: [.text(session), .text(id)], map: { ($0.text(0), $0.text(1), $0.text(2), $0.text(3)) })
            else { throw ToolFailure.conflict }
            var state = "cancelled"
            var result = ""
            if approve {
                guard (try access()[row.1] ?? .off).rawValue >= AgentAccess.confirm.rawValue else { throw ToolFailure.denied }
                do {
                    // Compare inside a savepoint so stale previews cannot commit even a partial edit.
                    let change = try db.inTransaction {
                        let change = try apply(row.0, object(Data(row.2.utf8)))
                        guard change.baseline == row.3 else { throw ToolFailure.conflict }
                        return change
                    }
                    result = try change.receipt()
                    state = change.unchanged ? "unchanged" : "saved"
                } catch ToolFailure.conflict { state = "conflict" }
            }
            if result.isEmpty { result = try toolJSON(["status": state]) }
            try db.execute("UPDATE chat_tool_actions SET status=?,result=?,args='',baseline='' WHERE id=?",
                           params: [.text(state), .text(result), .text(id)])
            return state
        }
    }

    func performWrite(_ name: String, _ args: Arguments, source: String, context: ToolContext, mode: AgentAccess) throws -> String {
        guard mode == .direct || mode == .confirm else { throw ToolFailure.denied }
        let fingerprint = sha256Hex(name + (try toolJSON(args)))
        let identity: [SqliteValue] = [.text(context.session), .text(context.run), .text(fingerprint)]
        if let previous = try db.queryOne("""
            SELECT result FROM chat_tool_actions WHERE session_id=? AND run_id=? AND fingerprint=?
            """, params: identity, map: { $0.text(0) }) { return previous }
        var bound = args
        if source == "agents" {
            guard try documents.current().revision == context.revision else { throw ToolFailure.conflict }
        }
        if args.string("action") == "create", args["occurred_at"] == nil {
            bound["occurred_at"] = formatUtcMicros(db.clock.nowUtcMicros())
        }
        let id = randomLowercaseUUIDv4()
        let change: AgentChange
        var pending = false
        do {
            change = try db.inTransaction {
                let candidate = try apply(name, bound)
                // Exercise the same service validation, then roll the preview and its sync sequence back.
                if mode == .confirm && !candidate.unchanged { throw candidate }
                return candidate
            }
        } catch let preview as AgentChange {
            change = preview
            pending = true
        }
        let status = pending ? "pending" : (change.unchanged ? "unchanged" : "saved")
        let result = try pending ? toolJSON(["status": status, "action_id": id, "instruction": "等待用户确认，尚未保存。"]) : change.receipt()
        let stored = pending ? try toolJSON(bound) : ""
        try db.execute("""
            INSERT INTO chat_tool_actions(session_id,run_id,fingerprint,id,name,source,status,preview,args,baseline,result)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)
            """, params: identity + [.text(id), .text(name), .text(source), .text(status), .text(change.preview),
                                    .text(stored), .text(pending ? change.baseline : ""), .text(result)])
        return result
    }

    private func apply(_ name: String, _ args: Arguments) throws -> AgentChange {
        if name == "agent_write_file" || name == "agent_edit_file" { return try changeDocument(name, args) }
        if name == "write_diary" { return try writeDiary(args) }
        let update = args.string("action") == "update"
        var patch = args
        if update {
            guard Set(args.keys) == ["action", "ref", "patch"], let changes = args["patch"] as? Arguments,
                  !changes.isEmpty else { throw ToolFailure.invalid }
            patch = changes
        } else if args.string("action") != "create" || args["patch"] != nil || args["ref"] != nil { throw ToolFailure.invalid }
        if let raw = patch["occurred_at"] as? String {
            if (try? parseUtcMicros(raw)) == nil {
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                guard let date = parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) else { throw ToolFailure.invalid }
                patch["occurred_at"] = formatUtcMicros(Int64((date.timeIntervalSince1970 * 1_000_000).rounded()))
            }
        }
        if name == "write_mood" { return try writeMood(args, patch: patch, update: update) }
        guard name == "write_custom_record" else { throw ToolFailure.invalid }
        return try writeCustom(args, patch: patch, update: update)
    }

    private func writeDiary(_ args: Arguments) throws -> AgentChange {
        let edit = args.string("action") == "edit"
        let keys: Set<String> = edit ? ["action", "ref", "old_text", "new_text"] : ["action", "date", "content_md"]
        guard Set(args.keys) == keys else { throw ToolFailure.invalid }
        let day = try edit ? key(args.string("ref"), kind: "diary") : validateLocalDate(args.string("date"))
        let snapshot = try diary.getDiarySnapshot(date: day)
        guard snapshot.state != .deleted, try diary.listConflicts(diaryDate: day).isEmpty else { throw ToolFailure.conflict }
        let token = ref("diary", day, snapshot.syncSeq)
        let current = snapshot.latest?.contentMd ?? ""
        let text: String
        let preview: String
        if edit {
            guard args.string("ref") == token else { throw ToolFailure.conflict }
            let old = normalizeLF(args.string("old_text")), new = normalizeLF(args.string("new_text"))
            let trim = CharacterSet.whitespacesAndNewlines
            guard !old.trimmingCharacters(in: trim).isEmpty, !new.trimmingCharacters(in: trim).isEmpty,
                  old.trimmingCharacters(in: trim) != current.trimmingCharacters(in: trim),
                  let range = current.range(of: old, options: .literal),
                  current.range(of: old, options: [.literal, .backwards]) == range else { throw ToolFailure.diary }
            text = current.replacingCharacters(in: range, with: new)
            preview = "\(day) · 替换日记片段\n\(old) → \(new)"
        } else {
            let addition = normalizeLF(args.string("content_md"))
            guard !addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolFailure.invalid }
            text = (current.isEmpty ? "" : current + "\n\n") + addition
            preview = "\(day) · 追加日记\n\(addition)"
        }
        if utf8Equal(text, current) {
            return AgentChange(baseline: token, preview: preview, token: token, day: day, unchanged: true)
        }
        let entry = try diary.saveDiary(date: day, contentMd: text, expected: snapshot.toExpectedVersion())
        return AgentChange(baseline: token, preview: preview, token: ref("diary", day, entry.syncSeq), day: day)
    }

    private func writeMood(_ args: Arguments, patch: Arguments, update: Bool) throws -> AgentChange {
        let score = patch["score"] as? Int64, words = patch["mood_words"] as? [String]
        let factors = patch["factors"] as? [String], content = patch["content"] as? String
        let time = patch["occurred_at"] as? String
        let entry: MoodEntry
        let token = args.string("ref")
        let preview = "心情\n" + (try toolJSON(patch))
        if update {
            let id = try key(token, kind: "mood")
            let snapshot = try mood.getEntrySnapshot(id: id)
            guard let previous = snapshot.latest, token == ref("mood", id, snapshot.syncSeq) else { throw ToolFailure.conflict }
            if score ?? previous.score == previous.score, words ?? previous.moodWords == previous.moodWords,
               factors ?? previous.factors == previous.factors, content ?? previous.content == previous.content,
               time ?? previous.occurredAt == previous.occurredAt {
                return AgentChange(baseline: token, preview: preview, token: token,
                                   day: todayLocalDateString(date: try localDate(previous.occurredAt)), unchanged: true)
            }
            entry = try mood.updateEntry(id: id, score: score, moodWords: words, factors: factors, content: content,
                                         occurredAt: time, expected: snapshot.toExpectedVersion())
        } else {
            guard let score else { throw ToolFailure.invalid }
            entry = try mood.createEntry(score: score, moodWords: words ?? [], factors: factors ?? [],
                                         content: content ?? "", occurredAt: time)
        }
        return AgentChange(baseline: token, preview: preview, token: ref("mood", entry.id, entry.syncSeq),
                           day: todayLocalDateString(date: try localDate(entry.occurredAt)))
    }

    private func writeCustom(_ args: Arguments, patch: Arguments, update: Bool) throws -> AgentChange {
        let token = args.string("ref")
        let previous = update ? try records.getRecordSnapshot(id: key(token, kind: "custom")).latest : nil
        if update {
            guard let previous, previous.sourceKind == .manual,
                  token == ref("custom", previous.id, previous.syncSeq) else { throw ToolFailure.conflict }
        }
        let typeID = try previous?.typeId ?? key(args.string("type_ref"), kind: "type")
        guard let type = try records.listTypes().first(where: { $0.id == typeID }),
              !type.archived, type.sourceKind == .manual else { throw ToolFailure.denied }
        let typeToken = ref("type", type.id, type.syncSeq)
        if !update && typeToken != args.string("type_ref") { throw ToolFailure.conflict }
        var fields = previous?.fields ?? [:]
        for (field, value) in patch["fields"] as? Arguments ?? [:] {
            let raw = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            fields[field] = try RecordFieldValue.fromJSONValue(CanonicalJSON.decodeValue(from: String(decoding: raw, as: UTF8.self)))
        }
        let body = patch["content_md"] as? String, time = patch["occurred_at"] as? String
        let entry: CustomRecord
        let preview = type.name + "\n" + (try toolJSON(patch))
        if let previous {
            if fields == previous.fields, body ?? previous.contentMd == previous.contentMd, time ?? previous.occurredAt == previous.occurredAt {
                return AgentChange(baseline: token + typeToken, preview: preview, token: token,
                                   day: todayLocalDateString(date: try localDate(previous.occurredAt)), unchanged: true)
            }
            let expected = try ExpectedVersion.active(instanceId: db.instanceId, syncSeq: previous.syncSeq)
            entry = try records.updateManualRecord(id: previous.id, occurredAt: time, contentMd: body, fields: fields, expected: expected)
        } else {
            guard !fields.isEmpty || !(body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolFailure.invalid }
            entry = try records.createManualRecord(typeId: typeID, occurredAt: time, contentMd: body ?? "", fields: fields)
        }
        return AgentChange(baseline: token + typeToken, preview: preview, token: ref("custom", entry.id, entry.syncSeq),
                           day: todayLocalDateString(date: try localDate(entry.occurredAt)))
    }
}
