import SwiftUI

/// Full-screen voice recording overlay faithfully matching `.scratch/ios-navigation/voice.png`
/// and V3 `index.html`: bottom luminous electric-blue radial + linear gradient (shifting to
/// warm coral-red on upward drag >= 64pt), mic + session badge, prompt text, and 49-bar
/// live RMS symmetrical waveform. MVP scope: real audio recording + visual effect only;
/// ASR transcription and chat text dispatch remain intentionally blank.
struct VoiceRecordingOverlay: View {
    let isReady: Bool
    let isCancelling: Bool
    let sessionTitle: String
    let waveformLevels: [CGFloat] // 25 half-length history samples (index 0 = center newest)

    private static let totalBars = 49
    private static let centerIndex = 24

    var body: some View {
        ZStack(alignment: .bottom) {
            // 1. Full-screen dimming + bottom luminous gradient
            backgroundLayer
                .ignoresSafeArea()

            // 2. Bottom voice status cluster
            VStack(spacing: 15) {
                HStack(spacing: 7) {
                    Image(systemName: isCancelling ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text(sessionTitle)
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundColor(.white.opacity(0.95))

                Text(promptText)
                    .font(.system(size: 19, weight: .semibold))
                    .tracking(1.0)
                    .foregroundColor(.white)

                waveformView
                    .frame(height: 58)
                    .padding(.horizontal, 22)

                Text(subtitleText)
                    .font(.system(size: 12, weight: .regular))
                    .tracking(0.4)
                    .foregroundColor(.white.opacity(0.84))
            }
            .padding(.bottom, 42)
            .padding(.horizontal, 16)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
        .animation(.easeOut(duration: 0.16), value: isCancelling)
    }

    private var promptText: String {
        if isCancelling {
            return "松手取消"
        }
        return isReady ? "松手发送，上移取消" : "正在开启麦克风…"
    }

    private var subtitleText: String {
        if isCancelling {
            return "将放弃本次录音"
        }
        return isReady ? "仅录音效果 · 语音转文字尚未启用" : "首次授权后，请重新长按说话"
    }

    @ViewBuilder
    private var backgroundLayer: some View {
        if isCancelling {
            LinearGradient(
                stops: [
                    .init(color: Color(lpHex: "#13070d").opacity(0.32), location: 0.0),
                    .init(color: Color(lpHex: "#170c1b").opacity(0.72), location: 0.58),
                    .init(color: Color(lpHex: "#702937").opacity(0.94), location: 0.74),
                    .init(color: Color(lpHex: "#cc5053"), location: 0.88),
                    .init(color: Color(lpHex: "#ed8a77"), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            ZStack {
                LinearGradient(
                    stops: [
                        .init(color: Color(lpHex: "#08111b").opacity(0.38), location: 0.0),
                        .init(color: Color(lpHex: "#071729").opacity(0.74), location: 0.56),
                        .init(color: Color(lpHex: "#0c3463").opacity(0.95), location: 0.73),
                        .init(color: Color(lpHex: "#187bea"), location: 0.87),
                        .init(color: Color(lpHex: "#31a6ff"), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                RadialGradient(
                    stops: [
                        .init(color: Color(lpHex: "#0765ee").opacity(0.95), location: 0.0),
                        .init(color: Color(lpHex: "#0b72e4").opacity(0.55), location: 0.55),
                        .init(color: .clear, location: 1.0),
                    ],
                    center: UnitPoint(x: 0.5, y: 1.03),
                    startRadius: 10,
                    endRadius: 245
                )
            }
        }
    }

    private var waveformView: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<Self.totalBars, id: \.self) { idx in
                let distance = abs(idx - Self.centerIndex)
                let amplitude: CGFloat = {
                    guard isReady, !isCancelling, distance < waveformLevels.count else { return 0 }
                    return waveformLevels[distance]
                }()
                let maxBar = max(8.0, 49.0 - CGFloat(distance) * 1.2)
                let barHeight = 6.0 + amplitude * maxBar
                let edgeOpacity: Double = {
                    if idx == 0 || idx == Self.totalBars - 1 { return 0.22 }
                    if idx == 1 || idx == Self.totalBars - 2 { return 0.52 }
                    return 0.96
                }()

                Capsule(style: .continuous)
                    .fill(Color.white.opacity(edgeOpacity))
                    .frame(maxWidth: 4.5, minHeight: 6, maxHeight: barHeight)
                    .frame(height: barHeight)
            }
        }
        .animation(.linear(duration: 0.045), value: waveformLevels)
    }
}
