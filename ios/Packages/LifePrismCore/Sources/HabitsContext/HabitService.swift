import Foundation
import LifePrismShared
import LifePrismInfra

public final class HabitService: @unchecked Sendable {
    private let db: SqliteDatabase
    private let rows: HabitRows
    public init(db: SqliteDatabase) { self.db = db; rows = HabitRows(db: db) }

    public func read(zone: TimeZone = .autoupdatingCurrent) throws -> HabitBoard {
        try db.inRead { try snapshot(zone) }
    }

    private func snapshot(_ fallback: TimeZone) throws -> HabitBoard {
        var zone = fallback
        if let row = try rows.fetch("zone"), case .zone(let name) = try HabitFact(row), let saved = TimeZone(identifier: name) {
            zone = saved
        }
        let now = Date(timeIntervalSince1970: Double(db.clock.nowUtcMicros())/1_000_000)
        let key = todayLocalDateString(date: now, timeZone: zone)
        let today = try Civil.day(key)
        var profiles = [String:Profile]()
        var plans = [String:(Int,Plan)]()
        var days = [String:Set<Int>]()
        var chains = [HabitChain]()
        var heat = [Int:Int]()
        let revision = try db.queryOne("SELECT MAX(sync_seq) FROM habit_facts") { $0.int64(0) } ?? 0
        let cursor = try db.openCursor("SELECT \(HabitRows.columns) FROM habit_facts WHERE deleted_at IS NULL ORDER BY id",params: [],map: HabitRows.row)
        defer { cursor.close() }
        while let row = try cursor.next() {
            switch try HabitFact(row) {
            case .profile(let id,let p): profiles[id] = p
            case .plan(let id,let date,let p):
                if date <= key { plans[id] = (try Civil.day(date),p) }
            case .day(let id,let date,true):
                if date <= key { days[id,default: []].insert(try Civil.day(date)) }
            case .chain(let id,let c): chains.append(HabitChain(id,c))
            default: break
            }
        }
        let cards: [HabitItem] = profiles.keys.sorted().compactMap { id in
            guard let (start,p) = plans[id], let profile = profiles[id] else { return nil }
            let marks = days[id] ?? []
            for d in marks where d >= today-83 { heat[d-today,default: 0] += 1 }
            return HabitItem(id: id, profile: profile, plan: p, start: start, today: today, marks: marks)
        }
        let visible = Set(cards.map(\.id))
        for i in chains.indices { chains[i].steps.removeAll { !visible.contains($0) } }
        return HabitBoard(instance: db.instanceId, revision: revision, zone: zone.identifier, day: today,
                          cards: cards, chains: chains.filter { !$0.steps.isEmpty }, heat: heat)
    }

    @discardableResult
    public func perform(_ command: HabitCommand, on base: HabitBoard) throws -> HabitBoard {
        try db.inTransaction {
            guard let zone = TimeZone(identifier: base.zone) else { throw invalid("时区无效") }
            let state = try snapshot(zone)
            guard base.instance == state.instance, base.day == state.day, base.zone == state.zone,
                  state.revision == base.revision else { throw invalid("日期或习惯已变化，请刷新后重试") }
            if try rows.fetch("zone") == nil { try rows.write("zone", HabitZone(zone: base.zone)) }
            try apply(command, state)
            return try snapshot(zone)
        }
    }

    private func apply(_ command: HabitCommand, _ board: HabitBoard) throws {
        func card(_ id: String) throws -> HabitItem {
            guard let h = board.cards.first(where: { $0.id == id }) else { throw invalid("习惯已删除") }
            return h
        }
        func plan(_ h: HabitItem, _ reason: String) throws {
            try rows.write("plan:\(h.id):\(Civil.key(board.day))",
                           Plan(level: h.level, days: h.days.sorted(), frequency: h.code, reason: reason))
        }
        switch command {
        case .save(var h, let confirmed):
            h.name = h.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let old = board.cards.first { $0.id == h.id }
            guard !h.days.isEmpty, (0...4).contains(h.level), HabitItem.frequencies[h.frequency] != nil else { throw invalid() }
            if old == nil, try rows.fetch("profile:"+h.id) != nil { throw invalid("习惯已变化，请刷新") }
            let changed = old?.days != h.days || old?.level != h.level || old?.frequency != h.frequency
            if old != nil && changed && !confirmed { throw invalid("请确认调整计划") }
            if old?.profile != h.profile { try rows.write("profile:"+h.id,h.profile) }
            if changed || old?.paused != h.paused {
                try plan(h, h.paused ? "pause" : old == nil ? "create" : changed ? "adjust" : "resume")
            }
        case .mark(let id, let offset, let done):
            let h = try card(id)
            guard (offset == 0 && h.active) || (done && h.eligible(offset)) else { throw invalid("不在本轮可打卡范围内") }
            try rows.write("day:\(id):\(Civil.key(board.day+offset))", HabitDay(done: done ? 1 : 0))
        case .pause(let id, let pause):
            let h = try card(id)
            guard h.paused != pause else { throw invalid() }
            try plan(h, pause ? "pause" : "resume")
        case .restart(let id):
            let h = try card(id)
            guard h.pending else { throw invalid() }
            try plan(h,"restart")
        case .delete(let id):
            _ = try card(id)
            try rows.delete("profile:"+id)
            for var c in board.chains where c.steps.contains(id) {
                c.steps.removeAll { $0 == id }
                if c.steps.isEmpty { try rows.delete("chain:"+c.id) }
                else { try rows.write("chain:"+c.id,c.body) }
            }
        case .chain(var chain):
            chain.anchor = chain.anchor.trimmingCharacters(in: .whitespacesAndNewlines)
            let old = board.chains.first { $0.id == chain.id }
            if chain.name.isEmpty || chain.name == old?.anchor { chain.name = String(chain.anchor.prefix(80)) }
            let allowed = Set(board.cards.filter(\.active).map(\.id)).union(old?.steps ?? [])
            guard Set(chain.steps).isSubset(of: allowed) else { throw invalid("请检查链条步骤") }
            try rows.write("chain:"+chain.id,chain.body)
        case .removeChain(let id):
            guard board.chains.contains(where: { $0.id == id }) else { throw invalid() }
            try rows.delete("chain:"+id)
        }
    }
}
