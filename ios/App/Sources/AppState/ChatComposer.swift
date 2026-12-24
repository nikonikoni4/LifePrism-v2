import ChatContext
import LifePrismAdapters
import LifePrismShared
import SwiftUI

@MainActor
final class ChatComposer: ObservableObject {
    struct Photo: Identifiable {
        let id = UUID().uuidString
        let bytes: Data
        let thumbnail: UIImage
    }
    struct Turn {
        let requestID: UUID
        let photos: [Photo]
        let scope: String
        let retry: ChatTurnRecord?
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

    @Published var photos: [String: [Photo]] = [:]
    @Published private(set) var preparing = false
    @Published var voiceMode = false
    @Published var drafts: [String: String] = [:]
    @Published var dictated: Dictated?
    @Published var focusRequest = UUID()
    @Published private(set) var pending: [String: Turn] = [:]
    @Published private(set) var sending: String?
    private var task: Task<Void, Never>?
    var running: Bool { sending != nil }

    func canDictateDirectly(_ session: String) -> Bool {
        !running && !preparing && (photos[session] ?? []).isEmpty
    }

    func hasDraft(_ id: String) -> Bool {
        !(drafts[id] ?? "").isEmpty || photos[id]?.isEmpty == false || preparing
    }

    func add(_ sources: [JournalPhotoSource], session: String, store: AppStore) async {
        guard !preparing, !running else { return }
        preparing = true
        defer { preparing = false }
        for source in sources {
            guard (photos[session]?.count ?? 0) < ChatImages.limit else { break }
            do {
                let (data, thumb) = try await source.prepare(maxPixelSize: 200)
                guard data.count <= ChatImages.byteLimit else {
                    store.showToast("照片压缩后仍超过 3 MiB，请选择较小的照片")
                    continue
                }
                photos[session, default: []].append(Photo(bytes: data, thumbnail: thumb))
            } catch { store.showToast("无法读取照片，请重新选择") }
        }
    }

    func receive(_ text: String, session: String, direct: Bool, store: AppStore) {
        guard store.activeChatSessionID == session else {
            drafts[session] = [drafts[session], text].compactMap { $0 }.joined(separator: "\n")
            store.showToast("已将识别文字保留在原会话草稿中")
            return
        }
        store.popToRoot(.chat)
        if store.selectedTab != .chat { store.selectTab(.chat) }
        if direct && canDictateDirectly(session) && store.models.contains(where: { $0.selectedModel != nil && $0.hasKey }) {
            send(text, store: store, keepDraft: true)
        } else {
            voiceMode = false
            if !(drafts[session] ?? "").isEmpty { dictated = Dictated(session: session, text: text) }
            else { drafts[session] = text; focusRequest = UUID() }
        }
    }

    func restore(_ turn: Turn) {
        guard !running, !hasDraft(turn.session) else { return }
        drafts[turn.session] = turn.question
        photos[turn.session] = turn.photos
        pending[turn.session] = nil
        voiceMode = false
        focusRequest = UUID()
    }

    func stop() { task?.cancel() }

    func send(_ raw: String, store: AppStore, keepDraft: Bool = false,
              resending: Turn? = nil, retry: ChatTurnRecord? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = store.activeChatSessionID
        let selected = resending?.photos ?? (keepDraft ? [] : photos[id] ?? [])
        guard !running, !preparing, !text.isEmpty || !selected.isEmpty else { return }
        guard let provider = store.models.first(where: { $0.selectedModel != nil && $0.hasKey }),
              let model = provider.selectedModel else {
            store.showToast("请先选择聊天模型并填写密钥")
            return
        }
        let scope = ChatImages.scope(LlmProviderConfig(providerKind: provider.kind, baseURL: provider.baseURL,
                                                       model: model, apiKey: ""))
        if let resending, !selected.isEmpty, resending.scope != scope {
            store.showToast("模型已更换，请重新选择图片后发送")
            return
        }
        let original = resending?.retry ?? retry
        let title = store.activeChatSessionName
        let requestID = resending?.requestID ?? UUID()
        pending[id] = Turn(requestID: requestID, photos: selected, scope: scope, retry: original, session: id, question: text)
        if !keepDraft { drafts[id] = nil; photos[id] = nil }
        sending = id
        task = Task { [weak store] in
            defer { sending = nil; task = nil }
            guard let store else { return }
            do {
                try await store.sendChat(session: id, name: title, text: text,
                                         modelID: provider.id, model: model, expectedScope: scope,
                                         photos: selected.map(\.bytes), retry: original, requestID: requestID,
                                         onStepReset: { [weak self] in await self?.resetStep(in: id) }) { [weak self] part in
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

    private func resetStep(in session: String) {
        guard sending == session else { return }
        pending[session]?.answer = ""
    }

    private func append(_ part: String, to session: String) {
        guard sending == session, task?.isCancelled != true else { return }
        pending[session]?.answer.append(part)
    }
}
