import Foundation
import LifePrismShared
import SwiftUI
import UIKit

/// Shared `@MainActor` controller driving the blue-gradient voice recording overlay
/// for BOTH the Home bottom-center "聊天" pod long-press AND the Chat screen direct long-press.
/// MVP scope: real microphone recording + live 30fps RMS waveform visualization only;
/// ASR transcription and dispatching transcribed messages into chat are intentionally left blank.
@MainActor
final class VoiceOverlayController: ObservableObject {
    @Published private(set) var isVisible: Bool = false
    @Published private(set) var isReady: Bool = false
    @Published private(set) var isCancelling: Bool = false
    @Published private(set) var sessionTitle: String = "日常记录"
    @Published private(set) var waveformLevels: [CGFloat] = Array(repeating: 0, count: 25)

    private var activePressToken: UUID?
    private var detectedSound: Bool = false
    private var safetyTimeoutTask: Task<Void, Never>?

    private let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    private let impactLight = UIImpactFeedbackGenerator(style: .light)
    private let selectionHaptic = UISelectionFeedbackGenerator()

    func beginHold(store: AppStore) {
        guard activePressToken == nil else { return }
        guard let recorder = store.voiceRecorder else {
            store.showToast("录音组件尚未初始化")
            return
        }

        let token = UUID()
        activePressToken = token
        detectedSound = false
        sessionTitle = store.activeChatSessionName
        isReady = false
        isCancelling = false
        waveformLevels = Array(repeating: 0, count: 25)
        isVisible = true

        impactMedium.prepare()
        impactMedium.impactOccurred()

        // 60-second safety cap matching V3 prototype
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled, let self = self, self.activePressToken == token else { return }
            self.abort(store: store, toast: "已达单次录音上限，已自动停止")
        }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                try await recorder.startRecording { [weak self] level in
                    Task { @MainActor [weak self] in
                        self?.ingestLevel(level, token: token)
                    }
                }
                guard self.activePressToken == token else {
                    await recorder.cancelRecording()
                    return
                }
                self.isReady = true
                self.impactLight.prepare()
                self.impactLight.impactOccurred()
                store.logs.append("Voice overlay recording started (MVP visual + audio capture)")
            } catch {
                guard self.activePressToken == token else { return }
                self.resetVisualState()
                let msg = error.localizedDescription
                store.logs.append("Voice overlay start failed: \(msg)")
                store.showToast(msg, durationSeconds: 3.0)
            }
        }
    }

    func setCancelZone(_ cancelling: Bool) {
        guard activePressToken != nil, isVisible else { return }
        if isCancelling != cancelling {
            isCancelling = cancelling
            selectionHaptic.prepare()
            selectionHaptic.selectionChanged()
        }
    }

    func finishHold(cancelled: Bool, store: AppStore) {
        guard activePressToken != nil else { return }
        let wasReady = isReady
        let hadSound = detectedSound
        resetVisualState()

        guard let recorder = store.voiceRecorder else { return }

        if cancelled {
            Task {
                await recorder.cancelRecording()
            }
            store.showToast("已取消录音")
            return
        }

        if !wasReady {
            Task {
                await recorder.cancelRecording()
            }
            store.showToast("麦克风尚未就绪，请授权后重新长按")
            return
        }

        Task { @MainActor in
            do {
                let result = try await recorder.stopRecording()
                // MVP boundary: clean up temporary audio clip; ASR & chat dispatch are intentionally blank.
                if let url = result?.fileURL {
                    try? FileManager.default.removeItem(at: url)
                }
                let seconds = result?.durationSeconds ?? 0
                store.logs.append("Voice overlay recording stopped (duration=\(String(format: "%.2f", seconds))s, hadSound=\(hadSound), ASR deferred)")
                if !hadSound && seconds < 0.4 {
                    store.showToast("未检测到明显声音")
                } else {
                    store.showToast(String(format: "已完成 %.1f 秒录音（语音转文字待接入）", max(0.1, seconds)))
                }
            } catch {
                store.logs.append("Voice overlay stop error: \(error.localizedDescription)")
                store.showToast("停止录音失败")
            }
        }
    }

    func abort(store: AppStore, toast: String? = nil) {
        guard activePressToken != nil || isVisible else { return }
        resetVisualState()
        if let recorder = store.voiceRecorder {
            Task {
                await recorder.cancelRecording()
            }
        }
        if let toast = toast {
            store.showToast(toast)
        }
    }

    private func ingestLevel(_ level: Float, token: UUID) {
        guard activePressToken == token, isVisible else { return }
        let clamped = max(0, min(1, level))
        if clamped > 0.05 {
            detectedSound = true
        }
        // Subtle gentle organic curve mirroring V3 index.html `sqrt(rms * scale)`
        let shaped = CGFloat(sqrt(clamped))
        var next = waveformLevels
        if next.count > 1 {
            for i in stride(from: next.count - 1, through: 1, by: -1) {
                next[i] = next[i - 1]
            }
            next[0] = shaped
        }
        waveformLevels = next
    }

    private func resetVisualState() {
        activePressToken = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        isVisible = false
        isReady = false
        isCancelling = false
        detectedSound = false
        waveformLevels = Array(repeating: 0, count: 25)
    }
}
