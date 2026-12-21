import Foundation
import LifePrismShared

/// The recognizer can finalize before or after the user releases. Require both, in either order.
/// A preview is never a substitute for a final result.
struct DictationTranscript {
    private(set) var released = false
    private(set) var finalText: String?

    mutating func receive(_ text: String, isFinal: Bool) throws -> SpeechInputEvent? {
        guard finalText == nil else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            guard !value.isEmpty else { throw SpeechInputError.noSpeech }
            finalText = value
            if released { return .finalText(value) }
        }
        return .preview(value)
    }

    mutating func release() -> SpeechInputEvent? {
        guard !released else { return nil }
        released = true
        return finalText.map(SpeechInputEvent.finalText)
    }
}

#if os(iOS)
@preconcurrency import AVFoundation
@preconcurrency import Speech

/// An in-memory microphone tap feeds only the local recognizer. No temporary files or cloud fallback.
public actor OnDeviceSpeechInput: SpeechInputProtocol {
    private typealias Output = AsyncThrowingStream<SpeechInputEvent, Error>.Continuation
    private var active: UUID?
    private var output: Output?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var engine: AVAudioEngine?
    private var interruption: NSObjectProtocol?
    private var timer: Task<Void, Never>?
    private var transcript = DictationTranscript()
    private var audioActive = false

    public init() {}

    public func begin(id: UUID, language: String) async throws -> AsyncThrowingStream<SpeechInputEvent, Error> {
        try Task.checkCancellation()
        if active != nil { end(error: CancellationError()) }
        active = id
        transcript = DictationTranscript()
        do {
            let audio = AVAudioSession.sharedInstance()
            let microphone = await withCheckedContinuation { reply in
                audio.requestRecordPermission { reply.resume(returning: $0) }
            }
            try checkActive(id)
            guard microphone else { throw SpeechInputError.microphoneDenied }
            let allowed = await withCheckedContinuation { reply in
                SFSpeechRecognizer.requestAuthorization { reply.resume(returning: $0 == .authorized) }
            }
            try checkActive(id)
            guard allowed else { throw SpeechInputError.speechDenied }
            guard let local = SFSpeechRecognizer(locale: Locale(identifier: language)),
                  local.isAvailable, local.supportsOnDeviceRecognition else {
                throw SpeechInputError.unavailable
            }

            try audio.setCategory(.record, mode: .measurement, options: [.allowBluetooth])
            try audio.setActive(true)
            audioActive = true
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw SpeechInputError.interrupted }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            request.taskHint = .dictation

            let (stream, sink) = AsyncThrowingStream<SpeechInputEvent, Error>.makeStream()
            sink.onTermination = { [weak self] _ in Task { await self?.cancel(id: id) } }
            output = sink
            self.recognizer = local
            self.request = request
            interruption = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: audio, queue: nil
            ) { [weak self] _ in
                Task { await self?.fail(id, .interrupted) }
            }
            recognition = local.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let final = result?.isFinal == true
                let failed = error != nil
                Task { await self?.receive(id, text: text, final: final, failed: failed) }
            }
            Self.attachTap(to: node, format: format, request: request, output: sink)
            self.engine = engine
            engine.prepare()
            try engine.start()
            try checkActive(id)
            setTimeout(id, seconds: 60)
            return stream
        } catch {
            let safeError: Error
            if error is CancellationError { safeError = CancellationError() }
            else { safeError = error as? SpeechInputError ?? .interrupted }
            if active == id { end(error: safeError) }
            throw safeError
        }
    }

    private static func attachTap(to node: AVAudioInputNode, format: AVAudioFormat,
                                  request: SFSpeechAudioBufferRecognitionRequest, output: Output) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            let count = Int(buffer.frameLength)
            guard count > 0, let samples = buffer.floatChannelData?[0] else { return }
            var energy: Float = 0
            for index in 0..<count { energy += samples[index] * samples[index] }
            let rms = sqrt(energy / Float(count))
            let decibels = 20 * log10(max(0.00001, rms))
            output.yield(.level(min(1, max(0, (decibels + 55) / 51))))
        }
    }

    private func checkActive(_ id: UUID) throws {
        try Task.checkCancellation()
        guard active == id else { throw CancellationError() }
    }

    private func receive(_ id: UUID, text: String?, final: Bool, failed: Bool) {
        guard active == id, transcript.finalText == nil else { return }
        guard !failed, let text else {
            end(error: SpeechInputError.interrupted)
            return
        }
        do {
            let event = try transcript.receive(text, isFinal: final)
            if final { stopAudio() }
            if let event { output?.yield(event) }
            if final && transcript.released { end() }
        } catch { end(error: error) }
    }

    public func finish(id: UUID) {
        guard active == id, !transcript.released else { return }
        guard output != nil else { end(error: CancellationError()); return }
        stopAudio()
        if let event = transcript.release() {
            output?.yield(event)
            end()
        } else {
            setTimeout(id, seconds: 6)
        }
    }

    public func cancel(id: UUID) {
        guard active == id else { return }
        end(error: CancellationError())
    }

    private func fail(_ id: UUID, _ error: SpeechInputError) {
        if active == id { end(error: error) }
    }

    private func setTimeout(_ id: UUID, seconds: UInt64) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
            catch { return }
            await self?.fail(id, .timeout)
        }
    }

    private func stopAudio() {
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        request?.endAudio()
        request = nil
        if audioActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioActive = false
        }
    }

    private func end(error: Error? = nil) {
        active = nil
        timer?.cancel()
        timer = nil
        stopAudio()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        transcript = DictationTranscript()
        output?.finish(throwing: error)
        output = nil
    }
}
#else
/// The macOS package test runner has no iOS microphone session.
public actor OnDeviceSpeechInput: SpeechInputProtocol {
    public init() {}
    public func begin(id: UUID, language: String) async throws -> AsyncThrowingStream<SpeechInputEvent, Error> {
        throw SpeechInputError.unavailable
    }
    public func finish(id: UUID) {}
    public func cancel(id: UUID) {}
}
#endif
