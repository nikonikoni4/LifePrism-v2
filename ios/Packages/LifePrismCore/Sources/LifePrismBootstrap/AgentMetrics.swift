import ActivityContext
import Foundation
import LifePrismShared
import RecordsContext

extension AgentTools {
    func customRows(_ args: Arguments, units: inout [String: String], writable: Bool) throws -> [AgentRow] {
        var selected: CustomRecordType?
        if let token = args["type_ref"] as? String {
            selected = try records.listTypes().first { ref("type", $0.id, $0.syncSeq) == token }
            guard let selected else { throw ToolFailure.conflict }
            units = Dictionary(uniqueKeysWithValues: selected.fields.map { ($0.fieldKey, $0.unit) })
        }
        func kind(_ key: String) -> RecordFieldKind? { selected?.fields.first { $0.fieldKey == key }?.kind }
        let filters = args["filters"] as? [Arguments] ?? []
        for filter in filters {
            guard let field = kind(filter.string("field")), (field == .text) == (filter["value"] is String),
                  (field == .text ? ["eq", "contains"] : ["eq", "lt", "lte", "gt", "gte"]).contains(filter.string("op"))
            else { throw ToolFailure.invalid }
        }
        for metric in args["metrics"] as? [Arguments] ?? [] {
            if metric.string("op") == "count" && metric["field"] == nil { continue }
            guard metric.string("op") != "count", let field = kind(metric.string("field")), field != .text else {
                throw ToolFailure.invalid
            }
        }
        for group in args["group_by"] as? [String] ?? [] where !["day", "type"].contains(group) {
            guard group.hasPrefix("field:"), kind(String(group.dropFirst(6))) == .text else { throw ToolFailure.invalid }
        }
        return try records.listRecords(typeId: selected?.id).compactMap { item -> AgentRow? in
            guard let type = item.type, !item.isDeletedTypeFallback else { return nil }
            let entry = item.record
            let fields: Arguments = entry.fields.mapValues { value -> Any in
                switch value {
                case .int(let number): return number
                case .double(let number): return number
                case .string(let text): return text
                }
            }
            guard filters.allSatisfy({ filter in
                let value = fields[filter.string("field")]
                if let text = value as? String {
                    return filter.string("op") == "eq" ? text == filter.string("value") : text.contains(filter.string("value"))
                }
                guard let a = (value as? NSNumber)?.doubleValue, let b = (filter["value"] as? NSNumber)?.doubleValue else { return false }
                switch filter.string("op") {
                case "eq": return a == b
                case "lt": return a < b
                case "lte": return a <= b
                case "gt": return a > b
                default: return a >= b
                }
            }) else { return nil }
            let date = try localDate(entry.occurredAt)
            return AgentRow(source: "custom", token: ref("custom", entry.id, entry.syncSeq),
                            day: todayLocalDateString(date: date), stamp: entry.occurredAt, text: entry.contentMd,
                            fields: ["type": type.name, "type_ref": ref("type", type.id, type.syncSeq),
                                     "fields": fields, "time": localTime(date), "writable": writable && item.canEdit])
        }
    }

    func activityRows(_ args: Arguments) throws -> [AgentRow] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = args.string("start_time", "00:00"), end = args.string("end_time", "24:00")
        let overnight = end < start
        let categories = try activity.listCategories()
        var category: String?
        if let token = args["category_ref"] as? String {
            category = categories.first { ref("category", $0.id, $0.name) == token }?.id
            guard category != nil, args["uncategorized"] as? Bool != true else { throw ToolFailure.conflict }
        }
        guard start != end else { throw ToolFailure.invalid }
        func instant(_ day: Date, _ time: String) throws -> Date {
            if time == "24:00", let tomorrow = calendar.date(byAdding: .day, value: 1, to: day) { return tomorrow }
            guard let hour = Int(time.prefix(2)), let minute = Int(time.suffix(2)),
                  let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
            else { throw ToolFailure.invalid }
            return date
        }
        let lo = try (args["start_date"] as? String).map { try localDayUtcBounds(dateString: $0).startUtc }
        var hi = try (args["end_date"] as? String).map { try localDayUtcBounds(dateString: $0).endUtc }
        if overnight, let upper = hi {
            hi = try localDayUtcBounds(dateString: todayLocalDateString(date: localDate(upper))).endUtc
        }
        let activities = try activity.listTimeline(startUtc: lo ?? "0001-01-01T00:00:00.000000Z",
                                                   endUtc: hi ?? "9999-12-31T23:59:59.999999Z")
        var rows = [AgentRow]()
        let details = args["ref"] != nil
        for item in activities {
            guard args["app"] == nil || args.string("app").lowercased() == item.app.lowercased(),
                  args["title"] == nil || item.title.localizedCaseInsensitiveContains(args.string("title")),
                  category == nil || category == item.categoryId || category == item.subcategoryId,
                  args["uncategorized"] as? Bool != true || item.categoryId == nil else { continue }
            let left = try localDate(item.startedAt), right = try localDate(item.endedAt)
            let original = try activity.repo.fetchWindowActivity(id: item.id)
            let token = ref("activity", item.id, original?.endedAt ?? item.endedAt)
            if details && args.string("ref") != token { continue }
            var day = calendar.startOfDay(for: left)
            if overnight { day = calendar.date(byAdding: .day, value: -1, to: day) ?? day }
            while day < right {
                guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                let low = details ? left : max(left, try instant(day, start))
                let high = details ? right : min(right, try instant(overnight ? tomorrow : day, end))
                if high > low {
                    let fields: Arguments = ["app": item.app, "start": localTime(low), "end": localTime(high),
                        "seconds": high.timeIntervalSince(low), "category": item.categoryName, "subcategory": item.subcategoryName ?? ""]
                    rows.append(AgentRow(source: "activity", token: token, day: todayLocalDateString(date: day),
                                         stamp: formatUtcMicros(Int64((low.timeIntervalSince1970 * 1_000_000).rounded())),
                                         text: item.title, fields: fields))
                }
                if details { break }
                day = tomorrow
            }
        }
        return rows
    }

    func aggregate(_ rows: [AgentRow], args: Arguments, groups: [String], metrics: [Any],
                   units: [String: String], source: String) -> Arguments {
        var buckets = [[String]: [String: Arguments]]()
        var order = [[String]]()
        for row in rows {
            var keys: [[String]] = [[]]
            let values = row.fields["fields"] as? Arguments ?? row.fields
            for group in groups {
                var parts: [String]
                if group == "day" { parts = [row.day] }
                else if group.hasPrefix("field:") { parts = [values.string(String(group.dropFirst(6)))] }
                else { parts = row.fields[group] as? [String] ?? [row.fields.string(group)] }
                if parts.isEmpty { parts = [""] }
                keys = keys.flatMap { prefix in parts.map { prefix + [$0] } }
            }
            for key in keys {
                if buckets[key] == nil { order.append(key) }
                if source == "activity" {
                    let old = buckets[key]?[row.token]?["seconds"] as? Double ?? 0
                    buckets[key, default: [:]][row.token] = ["seconds": old + (values["seconds"] as? Double ?? 0)]
                } else { buckets[key, default: [:]][row.token] = values }
            }
        }
        let results = order.map { key -> Arguments in
            let values = (buckets[key] ?? [:]).values
            var stats: Arguments = ["by": Dictionary(uniqueKeysWithValues: zip(groups, key)), "count": values.count]
            for metric in metrics {
                let custom = metric as? Arguments
                let parts = (metric as? String ?? "").split(separator: "_", maxSplits: 1).map(String.init)
                let op = custom?.string("op") ?? parts.first ?? ""
                if op == "count" { continue }
                let field = custom?.string("field") ?? parts.last ?? ""
                let numbers = values.compactMap { ($0[field] as? NSNumber)?.doubleValue }
                var value: Any = NSNull()
                if !numbers.isEmpty {
                    switch op {
                    case "min": value = numbers.min() ?? 0
                    case "max": value = numbers.max() ?? 0
                    case "sum": value = numbers.reduce(0, +)
                    default: value = numbers.reduce(0, +) / Double(numbers.count)
                    }
                }
                let summary: Arguments = ["value": value, "valid": numbers.count, "missing": values.count - numbers.count,
                                          "unit": units[field] ?? ""]
                stats[op + "_" + field] = summary
            }
            return stats
        }
        var result = page(results, args, key: "groups")
        if source == "activity" { result["coverage"] = "无活动记录时不能区分空闲、锁屏与未采集。" }
        return result
    }
}
