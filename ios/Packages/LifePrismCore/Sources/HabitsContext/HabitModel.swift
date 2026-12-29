import Foundation
import LifePrismShared

// Day offsets are Gregorian civil dates, independent of 23/25-hour local days.
enum Civil {
    static let utc = TimeZone(secondsFromGMT: 0)!
    static func day(_ key: String) throws -> Int {
        let bounds = try localDayUtcBounds(dateString: key, timeZone: utc)
        return Int(try parseUtcMicros(bounds.startUtc) / 86_400_000_000)
    }
    static func date(_ day: Int) -> Date { Date(timeIntervalSince1970: Double(day) * 86400) }
    static func key(_ day: Int) -> String { todayLocalDateString(date: date(day), timeZone: utc) }
    static func weekday(_ day: Int) -> Int { ((day + 3) % 7 + 7) % 7 + 1 }
}

public struct HabitItem: Identifiable, Sendable {
    public let id: String
    public var name = ""
    public var icon = "成长"
    public var minimum = ""
    public var cue = ""
    public var motivation = ""
    public var frequency = "每天"
    public var custom: Set<Int> = [1, 3, 5]
    public var level = 0
    public var paused = false
    public private(set) var pending = false
    public private(set) var age = 0
    public private(set) var hits: Set<Int> = []
    public private(set) var streak = 0
    public private(set) var totalHits = 0
    var today = 0
    public static let levels = ["萌芽","生根","成长","稳固","根深蒂固"]
    public static let weekdays = ["一","二","三","四","五","六","日"]
    static let frequencies = ["每天":"daily","工作日":"workdays","周末":"weekend","自定义":"custom"]
    public init() { id = UUIDv7Generator.shared.next() }
    var code: String { Self.frequencies[frequency] ?? "custom" }
    public var days: Set<Int> { Plan.presets[code].map(Set.init) ?? custom }
    public var schedule: String {
        frequency == "自定义" ? "周" + days.sorted().map { Self.weekdays[$0-1] }.joined(separator: "、") : frequency
    }
    public var weeks: Int { [2,3,4,8,12][level] }
    public var total: Int { weeks * days.count }
    public var goal: Int { (total * 85 + 99) / 100 }
    public var active: Bool { !paused && !pending }
    public var done: Bool { hits.contains(0) }
    public func due(_ offset: Int) -> Bool {
        offset >= -age && days.contains(Civil.weekday(today + offset))
    }
    public func eligible(_ offset: Int) -> Bool {
        !paused && (-6 ... -1).contains(offset) && offset >= -age &&
            offset <= weeks*7-1-age && !hits.contains(offset)
    }
    public var canBackfill: Bool { (-6 ... -1).contains(where: eligible) }
    var profile: Profile { Profile(name: name, icon: icon, cue: cue, minimum: minimum, motivation: motivation) }

    init(id: String, profile: Profile, plan: Plan, start: Int, today: Int, marks: Set<Int>) {
        self.id = id
        self.today = today
        name = profile.name
        icon = profile.icon
        minimum = profile.minimum
        cue = profile.cue
        motivation = profile.motivation
        frequency = Self.frequencies.first { $0.value == plan.frequency }?.key ?? "自定义"
        custom = Set(plan.days)
        level = plan.level
        paused = plan.reason == "pause"
        totalHits = marks.count
        guard !paused else { return }
        var boundary = start
        let sorted = marks.filter { $0 >= start && $0 <= today }.sorted()
        var offset = 0
        while true {
            let end = boundary + weeks*7-1
            var limit = offset
            while limit < sorted.count && sorted[limit] <= end { limit += 1 }
            if today <= end || limit - offset < goal {
                age = today-boundary
                pending = end < today
                hits = Set(sorted[offset..<limit].map { $0-today })
                break
            }
            offset = limit
            boundary = end+1
            level = min(level+1,4)
        }
        if days.count == 7 {
            var day = marks.contains(today) ? today : today-1
            while day >= start && marks.contains(day) { streak += 1; day -= 1 }
        } else {
            var monday = today - Civil.weekday(today) + 1
            streak = (max(start,monday)...today).filter(marks.contains).count
            while monday > start {
                let range = max(start,monday-7)..<monday
                let done = range.filter(marks.contains).count
                guard done >= range.filter({ days.contains(Civil.weekday($0)) }).count else { break }
                streak += done
                monday -= 7
            }
        }
    }
}

public struct HabitChain: Identifiable, Sendable {
    public let id: String
    public var name = ""
    public var anchor = ""
    public var reminder = ""
    public var steps: [String] = []
    public init() { id = UUIDv7Generator.shared.next() }
    init(_ id: String, _ body: ChainBody) {
        self.id = id
        name = body.name
        anchor = body.anchor
        reminder = body.reminder
        steps = body.steps
    }
    var body: ChainBody { ChainBody(name: name, anchor: anchor, reminder: reminder, steps: steps) }
}

public struct HabitBoard: Sendable {
    public let instance: String
    public let revision: Int64
    public let zone: String
    public let day: Int
    public let cards: [HabitItem]
    public let chains: [HabitChain]
    public let heat: [Int:Int]
    public func date(_ offset: Int) -> Date { Civil.date(day+offset) }
    public func label(_ offset: Int, weekday: Bool = true) -> String {
        let parts = Civil.key(day+offset).split(separator: "-")
        let suffix = weekday ? " 周" + HabitItem.weekdays[Civil.weekday(day+offset)-1] : ""
        return "\(Int(parts[1]) ?? 0)月\(Int(parts[2]) ?? 0)日" + suffix
    }
    public func week(_ ago: Int) -> (start: Int, end: Int, rate: Int?) {
        let start = 1-Civil.weekday(day)-7*ago
        let end = min(0,start+6)
        let rates: [Double] = cards.compactMap { card in
            guard card.active else { return nil }
            let expected = (start...end).filter(card.due).count
            guard expected > 0 else { return nil }
            let hits = (start...end).filter(card.hits.contains).count
            return min(1,Double(hits)/Double(expected))
        }
        let rate = rates.isEmpty ? nil : Int((rates.reduce(0,+)*100/Double(rates.count)).rounded(.toNearestOrEven))
        return (start,end,rate)
    }
}

public enum HabitCommand: Sendable {
    case save(HabitItem, confirmed: Bool)
    case mark(String, offset: Int, done: Bool)
    case pause(String, Bool)
    case restart(String)
    case delete(String)
    case chain(HabitChain)
    case removeChain(String)
}
