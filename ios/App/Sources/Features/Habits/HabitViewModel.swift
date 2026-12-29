import Foundation
import SwiftUI
import HabitsContext
import LifePrismShared

@MainActor
final class HabitViewModel: ObservableObject {
    private let store: AppStore
    @Published private(set) var board: HabitBoard?
    @Published private(set) var busy = false
    @Published var failure: String?
    private var generation = 0
    var cards: [HabitItem] { board?.cards ?? [] }
    var chains: [HabitChain] { board?.chains ?? [] }
    var active: [HabitItem] { cards.filter(\.active) }
    var planned: [HabitItem] { active.filter { $0.due(0) } }
    var pending: [HabitItem] { cards.filter(\.pending) }

    init(store: AppStore) { self.store = store }

    func load() async {
        guard !busy else { return }
        generation += 1
        let ticket = generation
        do {
            let value = try await store.runOnStorage { try $0.habits.read() }
            guard ticket == generation else { return }
            board = value
            failure = nil
        } catch {
            if ticket == generation { failure = "读取习惯失败，请重试" }
        }
    }

    func perform(_ command: HabitCommand, onSuccess: @escaping () -> Void = {}) {
        guard let base = board, !busy else { return }
        generation += 1
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do {
                let state = try await store.runOnStorage { try $0.habits.perform(command, on: base) }
                withAnimation(.easeInOut(duration: 0.2)) { board = state }
                onSuccess()
                await store.notifyLocalMutation()
            } catch SyncCoreError.validation(_, let detail) {
                failure = detail
            } catch {
                failure = "保存失败，请重试"
            }
        }
    }

    func toggle(_ id: String, _ offset: Int = 0, onSuccess: @escaping () -> Void = {}) {
        guard let h = cards.first(where: { $0.id == id }) else { return }
        perform(.mark(id, offset: offset, done: !h.hits.contains(offset)), onSuccess: onSuccess)
    }
}

extension HabitItem {
    static let symbols = ["成长":"leaf.fill", "阅读":"book.fill", "饮水":"drop.fill", "冥想":"figure.mind.and.body",
                          "运动":"figure.flexibility", "散步":"figure.walk", "晨起":"sun.max.fill", "睡眠":"moon.fill",
                          "日记":"pencil", "健康":"heart.fill", "音乐":"music.note", "语言":"globe"]
    var symbol: String {
        get { Self.symbols[icon] ?? "leaf.fill" }
        set { icon = Self.symbols.first { $0.value == newValue }?.key ?? "成长" }
    }
}
