import Foundation
import LifePrismShared

#if os(iOS)
import AVFoundation

/// Real iOS microphone recorder with live normalized RMS audio level metering for the voice waveform overlay.
/// Speech-to-text (ASR) and sending transcribed text to chat are intentionally left blank per MVP scope.
public final class AudioVoiceRecorder: VoiceRecorderProtocol, @unchecked Sendable {
    private let tempDirURL: URL
    private let lock = NSLock()
    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    private var startedAt: Date?
    private var meteringTask: Task<Void, Never>?

    public init(tempDirURL: URL) {
        self.tempDirURL = tempDirURL
    }

    public func startRecording(onLevel: @escaping @Sendable (Float) -> Void) async throws {
        let granted = await requestPermission()
        guard granted else {
            throw SyncCoreError.validation(
                code: "MICROPHONE_DENIED",
                detail: "未授予麦克风权限，请在系统设置中开启以使用语音录制效果。"
            )
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
        } catch {
            throw SyncCoreError.storage(detail: "Failed to configure AVAudioSession: \(error.localizedDescription)")
        }

        try FileManager.default.createDirectory(at: tempDirURL, withIntermediateDirectories: true)
        let fileURL = tempDirURL.appendingPathComponent("voice-\(UUID().uuidString).m4a", isDirectory: false)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]

        let newRecorder: AVAudioRecorder
        do {
            newRecorder = try AVAudioRecorder(url: fileURL, settings: settings)
            newRecorder.isMeteringEnabled = true
            guard newRecorder.prepareToRecord(), newRecorder.record() else {
                throw SyncCoreError.storage(detail: "AVAudioRecorder failed to start recording")
            }
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.storage(detail: "Failed to start AVAudioRecorder: \(error.localizedDescription)")
        }

        installRecorderLocked(newRecorder, fileURL: fileURL, onLevel: onLevel)
    }

    private func installRecorderLocked(
        _ newRecorder: AVAudioRecorder,
        fileURL: URL,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        lock.lock()
        meteringTask?.cancel()
        recorder?.stop()
        self.recorder = newRecorder
        self.currentURL = fileURL
        self.startedAt = Date()
        let task = Task { [weak self] in
            while !Task.isCancelled {
                let level = self?.sampleNormalizedLevel() ?? 0
                onLevel(level)
                try? await Task.sleep(nanoseconds: 33_000_000) // ~30 fps live waveform metering
            }
        }
        self.meteringTask = task
        lock.unlock()
    }

    public func stopRecording() async throws -> VoiceRecordingResult? {
        let (rec, url, start) = teardownLocked()
        rec?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        guard let fileURL = url else { return nil }
        let duration = start.map { max(0, Date().timeIntervalSince($0)) } ?? 0
        return VoiceRecordingResult(fileURL: fileURL, durationSeconds: duration)
    }

    public func cancelRecording() async {
        let (rec, url, _) = teardownLocked()
        rec?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if let fileURL = url {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func teardownLocked() -> (AVAudioRecorder?, URL?, Date?) {
        lock.lock()
        defer { lock.unlock() }
        meteringTask?.cancel()
        meteringTask = nil
        let rec = recorder
        let url = currentURL
        let start = startedAt
        recorder = nil
        currentURL = nil
        startedAt = nil
        return (rec, url, start)
    }

    private func sampleNormalizedLevel() -> Float {
        lock.lock()
        guard let rec = recorder, rec.isRecording else {
            lock.unlock()
            return 0
        }
        rec.updateMeters()
        let db = rec.averagePower(forChannel: 0) // typically -160 dB (silent) .. 0 dB (peak)
        lock.unlock()
        // Map [-55 dB, -4 dB] into [0.0, 1.0] smoothly for expressive visual bars.
        let minDb: Float = -55.0
        let maxDb: Float = -4.0
        if db <= minDb { return 0.0 }
        if db >= maxDb { return 1.0 }
        return (db - minDb) / (maxDb - minDb)
    }

    private func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
#else
/// macOS stub allowing `swift test` to compile & exercise voice workflows without iOS AVAudioSession.
public final class AudioVoiceRecorder: VoiceRecorderProtocol, @unchecked Sendable {
    private let tempDirURL: URL

    public init(tempDirURL: URL) {
        self.tempDirURL = tempDirURL
    }

    public func startRecording(onLevel: @escaping @Sendable (Float) -> Void) async throws {
        onLevel(0.25)
    }

    public func stopRecording() async throws -> VoiceRecordingResult? {
        nil
    }

    public func cancelRecording() async {}
}
#endif
