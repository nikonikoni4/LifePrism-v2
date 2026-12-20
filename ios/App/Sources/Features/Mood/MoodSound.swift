import AVFoundation
import Foundation
import SwiftUI

/// Short, local sine envelopes matching the canvas glide and seal sounds.
@MainActor
final class MoodSound: ObservableObject {
    private var players: [AVAudioPlayer] = []
    private var lastGlide = -Double.infinity

    func glide(score: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastGlide >= 0.15 else { return }
        lastGlide = now
        play(hz: 196 * pow(2.67, score / 100), duration: 0.45, volume: 0.025)
    }

    func seal(score: Double) {
        let root = 220 * pow(2.2, score / 100)
        play(hz: root, duration: 1.5, volume: 0.045)
        play(hz: root * 1.5, duration: 1.5, volume: 0.036, delay: 0.08)
    }

    func stop() {
        players.forEach { $0.stop() }
        players.removeAll()
    }

    private func play(hz: Double, duration: Double, volume: Double, delay: Double = 0) {
        let session = AVAudioSession.sharedInstance()
        guard session.category != .record else { return }
        do {
            // Ambient respects the silent switch and mixes with the user's music.
            if session.category != .ambient { try session.setCategory(.ambient) }
            let player = try AVAudioPlayer(data: Self.wave(hz: hz, duration: duration))
            player.volume = Float(volume)
            players.removeAll { !$0.isPlaying }
            if players.count >= 5 { players.removeFirst().stop() }
            players.append(player)
            if delay > 0 {
                player.play(atTime: player.deviceCurrentTime + delay)
            } else {
                player.play()
            }
        } catch {
            // A temporarily unavailable audio route must never block capturing a mood.
            stop()
        }
    }

    private static func wave(hz: Double, duration: Double) -> Data {
        let rate = 22_050
        let count = Int(Double(rate) * duration)
        let samples: [Int16] = (0..<count).map { index in
            let t = Double(index) / Double(rate)
            let gain = min(1, t / 0.03) * exp(-6 * t / duration)
            let value = sin(2 * Double.pi * hz * t) * gain * Double(Int16.max)
            return Int16(value).littleEndian
        }
        // Mono PCM, 16-bit little endian. Keep the whole WAV in memory.
        var data = Data("RIFF".utf8)
        func append32(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) }
        }
        append32(36 + count * 2)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append32(16)
        data.append(contentsOf: [1, 0, 1, 0])
        append32(rate)
        append32(rate * 2)
        data.append(contentsOf: [2, 0, 16, 0])
        data.append(contentsOf: "data".utf8)
        append32(count * 2)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
