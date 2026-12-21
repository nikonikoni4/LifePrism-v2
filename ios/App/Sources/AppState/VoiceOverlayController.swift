import LifePrismShared
import SwiftUI
import UIKit

@MainActor
final class VoiceOverlayController: ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var isReady = false
    @Published private(set) var isCancelling = false
    @Published private(set) var sessionTitle = ""
    @Published private(set) var transcript = ""
    @Published private(set) var released = false
    @Published private(set) var sendOnRelease = false
    @Published private(set) var waveformLevels = [CGFloat](repeating: 0, count: 25)

    private var token: UUID?
    private var listener: Task<Void, Never>?

    func beginHold(store: AppStore) {
        guard token == nil, let input = store.speechInput else { return }
        guard !store.composer.running else { store.showToast("请先停止当前回复"); return }
        let id = UUID()
        let session = store.activeChatSessionID
        token = id
        sessionTitle = store.activeChatSessionName
        sendOnRelease = UserDefaults.standard.bool(forKey: "lifeprism.dictation.send")
            && store.composer.canDictateDirectly(session)
            && store.models.contains { $0.selectedModel != nil && $0.hasKey }
        isVisible = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        listener = Task {
            do {
                let events = try await input.begin(id: id, language: "zh-CN")
                guard token == id else { await input.cancel(id: id); return }
                isReady = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                for try await event in events {
                    guard token == id, !Task.isCancelled else { return }
                    switch event {
                    case .level(let value):
                        waveformLevels.insert(CGFloat(sqrt(max(0, min(1, value)))), at: 0)
                        waveformLevels.removeLast()
                    case .preview(let text):
                        transcript = text
                    case .finalText(let text):
                        guard released, !isCancelling else { abort(store: store); return }
                        let direct = sendOnRelease
                        reset()
                        store.composer.receive(text, session: session, direct: direct, store: store)
                        return
                    }
                }
                if token == id { reset() }
            } catch {
                guard token == id else { return }
                reset()
                if !(error is CancellationError) {
                    store.showToast((error as? SpeechInputError)?.localizedDescription ?? "语音输入中断，请重试。",
                                    durationSeconds: 3)
                }
            }
        }
    }

    func setCancelZone(_ cancelling: Bool) {
        guard token != nil, !released, isCancelling != cancelling else { return }
        isCancelling = cancelling
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func finishHold(cancelled: Bool, store: AppStore) {
        guard let id = token, !released else { return }
        if cancelled || isCancelling { abort(store: store, toast: "已取消语音输入"); return }
        guard isReady, let input = store.speechInput else {
            abort(store: store, toast: "识别尚未就绪，请在授权完成后重新长按")
            return
        }
        released = true
        Task { await input.finish(id: id) }
    }

    func abort(store: AppStore, toast: String? = nil) {
        guard let id = token else { return }
        listener?.cancel()
        reset()
        if let input = store.speechInput { Task { await input.cancel(id: id) } }
        if let toast { store.showToast(toast) }
    }

    private func reset() {
        token = nil
        listener = nil
        isVisible = false
        released = false
        isReady = false
        isCancelling = false
        transcript = ""
        waveformLevels = Array(repeating: 0, count: 25)
    }
}
