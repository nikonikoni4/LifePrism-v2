import ChatContext
import Foundation
import LifePrismShared
import RecordsContext
import ValuesContext

public struct ChatRecordTarget: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case diary, mood, custom, activity, values, commitment
    }
    public let kind: Kind
    public let key: String

    fileprivate var accessKey: String { kind == .commitment ? "values" : kind.rawValue }
}

public struct ChatRecordCard: Identifiable, Sendable, Equatable {
    public let id: ChatRecordTarget
    public let title: String
    public let subtitle: String
}

public struct ChatRecordDetail: Sendable {
    public let card: ChatRecordCard
    public let day: String
    public let body: String
}

extension AgentTools {
    /// Both platforms emit kind:key:revision. A portable address can navigate, never authorize an edit.
    private func targets(_ steps: [ChatToolActivity], modes: [String: AgentAccess]) -> [ChatRecordTarget] {
        var seen = Set<ChatRecordTarget>()
        var result = [ChatRecordTarget]()
        for step in steps {
            guard let op = RecordOperation(rawValue: step.name), op != .list_options else { continue }
            let write = step.name.hasPrefix("write_")
            guard write ? (step.outcome == .saved || step.outcome == .unchanged) : step.outcome == .returned else { continue }
            let expected = op.spec.source
            for ref in step.references {
                guard let prefix = ref.token.firstIndex(of: ":"),
                      let kind = ChatRecordTarget.Kind(rawValue: String(ref.token[..<prefix])),
                      let suffix = ref.token.lastIndex(of: ":"), suffix > prefix,
                      ref.token[suffix...].utf8.count == 17,
                      ref.token[suffix...].dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      let key = try? self.key(ref.token, kind: kind.rawValue),
                      !key.utf8.contains(0), (try? requireIdentifier(key, label: "record")) != nil,
                      (try? validateLocalDate(ref.day)) != nil,
                      kind != .diary || ref.day == key,
                      write ? ref.source == nil : ref.source == kind.rawValue else { continue }
                let target = ChatRecordTarget(kind: kind, key: key)
                guard expected.isEmpty || expected == target.accessKey,
                      (modes[target.accessKey] ?? .off) != .off, seen.insert(target).inserted else { continue }
                result.append(target)
            }
        }
        return result
    }

    public func recordCards(for history: [String: [ChatToolActivity]]) throws -> [String: [ChatRecordCard]] {
        let modes = try access()
        var cache = [ChatRecordTarget: ChatRecordCard]()
        var result = [String: [ChatRecordCard]]()
        for (run, steps) in history {
            let cards = targets(steps, modes: modes).compactMap { target -> ChatRecordCard? in
                if let cached = cache[target] { return cached }
                guard let card = try? resolve(target)?.card else { return nil }
                cache[target] = card
                return card
            }
            if !cards.isEmpty { result[run] = cards }
        }
        return result
    }

    /// Re-read on tap: a displayed card may have been deleted, moved or disabled since rendering.
    public func recordDetail(for target: ChatRecordTarget) throws -> ChatRecordDetail? {
        guard (try access()[target.accessKey] ?? .off) != .off else { return nil }
        return try resolve(target)
    }

    private func resolve(_ target: ChatRecordTarget) throws -> ChatRecordDetail? {
        func detail(_ title: String, _ subtitle: String, _ day: String, _ body: String = "") -> ChatRecordDetail {
            let preview = subtitle.prefix(96).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let card = ChatRecordCard(id: target, title: String(title.prefix(80)), subtitle: preview)
            return ChatRecordDetail(card: card, day: day, body: body)
        }
        func stamp(_ raw: String) throws -> (String, String) {
            let date = try localDate(raw)
            return (todayLocalDateString(date: date), String(localTime(date).prefix(16)).replacingOccurrences(of: "T", with: " "))
        }
        let key = target.key
        switch target.kind {
        case .diary:
            guard let entry = try diary.getDiary(date: key) else { return nil }
            let parts = key.split(separator: "-")
            let label = parts.compactMap { Int($0) }
            guard label.count == 3 else { return nil }
            let year = key.prefix(4) == todayLocalDateString().prefix(4) ? "" : "\(label[0]) 年 "
            return detail("\(year)\(label[1]) 月 \(label[2]) 日的日记", entry.contentMd, key)
        case .mood:
            let snapshot = try mood.getEntrySnapshot(id: key)
            guard snapshot.state == .active, let entry = snapshot.latest else { return nil }
            let (day, time) = try stamp(entry.occurredAt)
            let word = entry.moodWords.first ?? "\(entry.score) 分"
            return detail("心情 · \(word)", time, day)
        case .activity:
            guard let entry = try activity.repo.fetchWindowActivity(id: key), !entry.isDeleted else { return nil }
            let (day, time) = try stamp(entry.startedAt)
            return detail("电脑活动 · \(entry.app)", time, day)
        case .custom:
            let snapshot = try records.getRecordSnapshot(id: key)
            guard snapshot.state == .active, let entry = snapshot.latest else { return nil }
            let type = try records.repo.fetchType(id: entry.typeId)
            let (day, time) = try stamp(entry.occurredAt)
            var lines = [String]()
            for key in entry.fields.keys.sorted() {
                guard let item = entry.fields[key] else { continue }
                let field = type?.fields.first { $0.fieldKey == key }
                let value: String
                switch item {
                case .int(let n): value = String(n)
                case .double(let n): value = String(n)
                case .string(let text): value = text
                }
                lines.append("\(field?.displayName ?? key) · \(value)\(field?.unit ?? "")")
            }
            if !entry.contentMd.isEmpty { lines.append(entry.contentMd) }
            let name = type?.name ?? "自定义记录"
            let title = entry.contentMd.split(whereSeparator: { $0.isNewline }).first.map { name + " · " + String($0.prefix(40)) } ?? name
            return detail(title, time, day, lines.joined(separator: "\n\n"))
        case .values:
            guard let value = try values.repo.fetchValue(id: key), !value.isDeleted else { return nil }
            return detail("核心价值 · \(value.keyword)", value.essence, "", value.essence)
        case .commitment:
            guard let item = try commitments.repo.fetchCommitment(id: key), !item.isDeleted else { return nil }
            let status: String
            switch item.status {
            case .active: status = "进行中"
            case .completed: status = "已完成"
            case .archived: status = "已归档"
            }
            let body = [item.content, item.statusNote].filter { !$0.isEmpty }.joined(separator: "\n\n")
            return detail("承诺 · \(item.content)", "\(item.valueLabel) · \(status)", "", body)
        }
    }
}
