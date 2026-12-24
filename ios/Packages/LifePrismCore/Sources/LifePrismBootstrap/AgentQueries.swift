import Foundation
import LifePrismShared
import RecordsContext
import ValuesContext

struct AgentRow {
    let source: String
    let token: String
    let day: String
    let stamp: String
    let text: String
    let fields: Arguments

    func item(keyword: String?) -> Arguments {
        var item: Arguments = ["source": source, "day": day, "ref": token]
        item.merge(fields) { _, current in current }
        if let keyword, !text.isEmpty { item["snippet"] = snippet(text, keyword) }
        if let nested = fields["fields"] as? Arguments {
            item["fields"] = nested.mapValues { value -> Any in
                if let text = value as? String { return snippet(text, keyword ?? "") }
                return value
            }
        }
        return item
    }

    func detail(_ args: Arguments) throws -> Arguments {
        var item = item(keyword: nil)
        var body = text
        if let field = args["field"] as? String {
            let names = ["diary": "content_md", "custom": "content_md", "mood": "content",
                         "activity": "title", "values": "essence", "commitment": "content"]
            if let value = (fields["fields"] as? Arguments ?? fields)[field] as? String { body = value }
            else if names[source] != field { throw ToolFailure.invalid }
            item = ["source": source, "day": day, "ref": token, "field": field]
        }
        let offset = min(args.int("offset"), body.unicodeScalars.count)
        let part = body.unicodeScalars.dropFirst(offset).prefix(args.int("max_chars", 2000))
        let end = offset + part.count
        item["text"] = String(part)
        item["truncated"] = end < body.unicodeScalars.count
        item["next_offset"] = end < body.unicodeScalars.count ? end as Any : NSNull()
        return item
    }
}

private func snippet(_ text: String, _ word: String) -> String {
    guard text.count > 180 else { return text }
    let match = text.range(of: word, options: .caseInsensitive)?.lowerBound ?? text.startIndex
    let offset = max(0, text.distance(from: text.startIndex, to: match) - 36)
    return (offset > 0 ? "…" : "") + String(text.dropFirst(offset).prefix(180)) + (text.count > offset + 180 ? "…" : "")
}

func page(_ items: [Arguments], _ args: Arguments, key: String = "items") -> Arguments {
    let offset = min(args.int("cursor"), items.count)
    let list = Array(items.dropFirst(offset).prefix(args.int("limit", 20)))
    let next = offset + list.count
    return [key: list, "total": items.count, "truncated": next < items.count,
            "next_cursor": next < items.count ? next as Any : NSNull()]
}

func localDate(_ stamp: String) throws -> Date {
    Date(timeIntervalSince1970: Double(try parseUtcMicros(stamp)) / 1_000_000)
}

func localTime(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .current
    return formatter.string(from: date)
}

private func contains(_ value: Any, keyword: String) -> Bool {
    if keyword.isEmpty { return true }
    if let text = value as? String { return text.localizedCaseInsensitiveContains(keyword) }
    if let dict = value as? Arguments { return dict.values.contains { contains($0, keyword: keyword) } }
    if let list = value as? [Any] { return list.contains { contains($0, keyword: keyword) } }
    return false
}

extension AgentTools {
    func query(_ name: String, _ args: Arguments, access: [String: AgentAccess]) throws -> Arguments {
        let word = args.string("keyword").trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "list_options" {
            let items = try options(args.string("kind"), access: access)
            return page(items.filter { contains($0.string("name"), keyword: word) }, args)
        }
        for key in ["start_date", "end_date"] where args[key] != nil { _ = try validateLocalDate(args.string(key)) }
        let first = args.string("start_date"), last = args.string("end_date", "9999-12-31")
        let groups = args["group_by"] as? [String] ?? []
        let metrics = args["metrics"] as? [Any] ?? []
        guard first <= last, Set(groups).count == groups.count, groups.isEmpty || !metrics.isEmpty else { throw ToolFailure.invalid }
        let sources: [String]
        if name == "get_record" {
            let kind = args.string("ref").split(separator: ":").first.map(String.init) ?? ""
            sources = [kind == "commitment" ? "values" : kind]
        } else if name == "search_records" {
            guard !word.isEmpty || args["start_date"] != nil || args["end_date"] != nil else { throw ToolFailure.invalid }
            sources = args["sources"] as? [String] ?? Self.sources.filter { access[$0] != nil }
        } else if let op = RecordOperation(rawValue: name) {
            sources = [op.spec.source]
        } else { throw ToolFailure.invalid }
        guard !sources.isEmpty, sources.allSatisfy({ Self.sources.contains($0) && access[$0] != nil }) else {
            throw ToolFailure.denied
        }
        var rows = [AgentRow]()
        var units = ["seconds": "秒", "score": "分"]
        for source in Self.sources where sources.contains(source) {
            let items: [AgentRow]
            switch source {
            case "diary":
                items = try diary.listActiveDiaries().map {
                    AgentRow(source: source, token: ref(source, $0.date, $0.syncSeq), day: $0.date,
                             stamp: $0.date, text: $0.contentMd, fields: [:])
                }
            case "mood": items = try moodRows(args)
            case "custom": items = try customRows(args, units: &units, writable: access[source] != .read)
            case "activity": items = try activityRows(args)
            case "values": items = try valueRows(args)
            default: throw ToolFailure.denied
            }
            for row in items where row.day >= first && row.day <= last {
                if name == "get_record" {
                    if row.token == args.string("ref") { return try row.detail(args) }
                    continue
                }
                let searchable: Any
                switch source {
                case "custom": searchable = [row.fields.string("type"), row.fields["fields"] ?? [:]] as [Any]
                case "activity": searchable = row.fields.string("app")
                default: searchable = row.fields
                }
                if contains(row.text, keyword: word) || contains(searchable, keyword: word) { rows.append(row) }
            }
        }
        if name == "get_record" { throw ToolFailure.conflict }
        let oldest = args.string("order") == "oldest"
        rows.sort {
            let left = ($0.day, $0.stamp, $0.token), right = ($1.day, $1.stamp, $1.token)
            return oldest ? left < right : left > right
        }
        if !metrics.isEmpty {
            return aggregate(rows, args: args, groups: groups, metrics: metrics, units: units, source: sources[0])
        }
        return page(rows.map { $0.item(keyword: word) }, args)
    }

    private func options(_ kind: String, access: [String: AgentAccess]) throws -> [Arguments] {
        guard let source = Self.options[kind], let mode = access[source] else { throw ToolFailure.denied }
        switch kind {
        case "record_types":
            return try records.listTypes().map { type -> Arguments in
                let fields = type.fields.map { field -> Arguments in
                    ["field_key": field.fieldKey, "display_name": field.displayName, "kind": field.kind.rawValue,
                     "unit": field.unit, "active": field.active, "highlight": field.highlight]
                }
                return ["type_ref": ref("type", type.id, type.syncSeq), "name": type.name, "fields": fields,
                        "description": type.description, "archived": type.archived,
                        "writable": mode != .read && type.sourceKind == .manual && !type.archived]
            }
        case "activity_categories":
            let categories = try activity.listCategories()
            return categories.map { category -> Arguments in
                let parent = categories.first { $0.id == category.parentId }
                return ["category_ref": ref("category", category.id, category.name), "name": category.name,
                        "enabled": true, "parent": parent?.name as Any? ?? NSNull()]
            }
        default:
            var items: [Arguments] = try mood.listWords(seedDefaults: false).map {
                ["kind": "word", "name": $0.name, "suggested_score": $0.suggestedScore]
            }
            items += try mood.listFactors(seedDefaults: false).map { ["kind": "factor", "name": $0.name] }
            return items
        }
    }

    private func moodRows(_ args: Arguments) throws -> [AgentRow] {
        let low = args.int("score_min"), high = args.int("score_max", 100)
        guard low <= high else { throw ToolFailure.invalid }
        return try mood.listEntries().compactMap { entry -> AgentRow? in
            guard entry.score >= low, entry.score <= high,
                  args["word"] == nil || entry.moodWords.contains(args.string("word")),
                  args["factor"] == nil || entry.factors.contains(args.string("factor")) else { return nil }
            let date = try localDate(entry.occurredAt)
            let fields: Arguments = ["score": entry.score, "word": entry.moodWords, "factor": entry.factors,
                                     "time": localTime(date)]
            return AgentRow(source: "mood", token: ref("mood", entry.id, entry.syncSeq),
                            day: todayLocalDateString(date: date), stamp: entry.occurredAt, text: entry.content, fields: fields)
        }
    }

    private func valueRows(_ args: Arguments) throws -> [AgentRow] {
        var rows = [AgentRow]()
        if args.string("scope") != "commitments" && args["status"] == nil {
            let universe = try values.getUniverse(seedDefaults: false)
            let names = Dictionary(uniqueKeysWithValues: universe.values.map { ($0.value.id, $0.value.keyword) })
            for group in universe.values {
                let value = group.value
                if let label = args["value_label"] as? String, label != value.keyword { continue }
                var fields: Arguments = ["keyword": value.keyword, "english": value.english]
                if args["include_scenarios"] as? Bool != false {
                    fields["scenarios"] = group.scenarios.map {
                        ["kind": $0.kind.rawValue, "context": $0.context, "commitment": $0.commitment, "practice": $0.practice]
                    }
                }
                if args["include_links"] as? Bool != false {
                    fields["links"] = universe.filaments.compactMap { link -> String? in
                        if link.fromValueId == value.id { return names[link.toValueId] }
                        return link.toValueId == value.id ? names[link.fromValueId] : nil
                    }
                }
                rows.append(AgentRow(source: "values", token: ref("values", value.id, value.syncSeq),
                                     day: todayLocalDateString(date: try localDate(value.updatedAt)), stamp: value.updatedAt,
                                     text: value.essence, fields: fields))
            }
        }
        if args.string("scope") != "values" {
            for item in try commitments.listCommitments() {
                if let label = args["value_label"] as? String, label != item.valueLabel { continue }
                if let status = args["status"] as? String, status != item.status.rawValue { continue }
                rows.append(AgentRow(source: "commitment", token: ref("commitment", item.id, item.syncSeq),
                                     day: todayLocalDateString(date: try localDate(item.updatedAt)), stamp: item.updatedAt,
                                     text: item.content, fields: ["status": item.status.rawValue, "status_note": item.statusNote,
                                                                  "value_label": item.valueLabel]))
            }
        }
        return rows
    }
}
