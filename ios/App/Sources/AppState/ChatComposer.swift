import ChatContext
import LifePrismAdapters
import LifePrismShared
import SwiftUI

@MainActor
final class ChatComposer: ObservableObject {
    struct Turn {
        let session: String
        let question: String
        var answer = ""
        var problem: String?
    }
    struct Dictated: Identifiable {
        let id = UUID()
        let session: String
        let text: String
    }

    @Published var voiceMode = false
    @Published var drafts: [String: String] = [:]
    @Published var dictated: Dictated?
    @Published var focusRequest = UUID()
    @Published private(set) var pending: [String: Turn] = [:]
    @Published private(set) var sending: String?
    private var task: Task<Void, Never>?
    var running: Bool { sending != nil }

    func hasDraft(_ id: String) -> Bool { !(drafts[id] ?? "").isEmpty }

    func receive(_ text: String, session: String, direct: Bool, store: AppStore) {
        guard store.activeChatSessionID == session else {
            drafts[session] = [drafts[session], text].compactMap { $0 }.joined(separator: "\n")
            store.showToast("已将识别文字保留在原会话草稿中")
            return
        }
        store.popToRoot(.chat)
        if store.selectedTab != .chat { store.selectTab(.chat) }
        if direct && !running && store.models.contains(where: { $0.selectedModel != nil && $0.hasKey }) {
            send(text, store: store, keepDraft: true)
        } else {
            voiceMode = false
            if hasDraft(session) { dictated = Dictated(session: session, text: text) }
            else { drafts[session] = text; focusRequest = UUID() }
        }
    }

    func stop() { task?.cancel() }

    func send(_ raw: String, store: AppStore, keepDraft: Bool = false) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !running, !text.isEmpty else { return }
        guard let provider = store.models.first(where: { $0.selectedModel != nil && $0.hasKey }),
              let model = provider.selectedModel else {
            store.showToast("请先选择聊天模型并填写密钥")
            return
        }
        let id = store.activeChatSessionID
        let title = store.activeChatSessionName
        pending[id] = Turn(session: id, question: text)
        if !keepDraft { drafts[id] = nil }
        sending = id
        task = Task { [weak store] in
            defer { sending = nil; task = nil }
            guard let store else { return }
            do {
                try await store.sendChat(session: id, name: title, text: text,
                                         modelID: provider.id, model: model) { [weak self] part in
                    await self?.append(part, to: id)
                }
                await store.notifyLocalMutation()
                pending[id] = nil
            } catch {
                let reason = (Task.isCancelled || error is CancellationError) ? "已停止回复" :
                    (error as? SyncCoreError)?.detail ?? "回复中断，请重试。"
                pending[id]?.problem = reason
                if (error as? SyncCoreError)?.code == "MODEL_CHANGED" { await store.refreshModels() }
            }
        }
    }

    private func append(_ part: String, to session: String) {
        guard sending == session, task?.isCancelled != true else { return }
        pending[session]?.answer.append(part)
    }
}
