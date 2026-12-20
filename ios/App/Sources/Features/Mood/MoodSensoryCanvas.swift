import SwiftUI

enum MoodScene: String, CaseIterable {
    case curtain = "开帘"
    case water = "浅澜"

    var hint: String {
        self == .curtain ? "左右轻拉素纱帘缘，让光线缓缓铺满留白" : "沿水平面左右轻拂，感受微澜与光色的过渡"
    }

    static func descriptor(_ score: Int64) -> (label: String, whisper: String) {
        switch score {
        case ...15: return ("微沉", "光影轻掩，允许自己先安静停靠一会儿")
        case ...30: return ("清冷", "空气微凉，心绪处在安静低回的状态")
        case ...45: return ("淡雾", "像隔着一层素纱，不急着分辨晴雨")
        case ...60: return ("平澜", "水面平缓，一切停在柔和的平衡里")
        case ...75: return ("舒朗", "晨光透进留白，呼吸渐渐松弛下来")
        case ...90: return ("澄明", "风轻窗明，内心透亮而轻盈")
        default: return ("晴暖", "暖意铺满视线，满是温煦的余韵")
        }
    }
}

/// Four stops per scene from Desktop sensoryPalette, interpolated in sRGB.
struct MoodWash {
    let top: Color
    let middle: Color
    let bottom: Color
    let tint: Color
    let light: Color
    let line: Color

    init(_ scene: MoodScene, score: Double) {
        let stops: [Double] = [0, 35, scene == .curtain ? 65 : 68, 100]
        let colors = scene == .curtain ? [
            ["d6dce2", "dee3e8", "d8dde2", "cad1d9", "ecf0f4", "76808a"],
            ["e4e7e9", "ebedee", "e6e7e7", "dadfe1", "f6f7f6", "84888c"],
            ["f2f0eb", "f7f5f0", "f2efe9", "e8e4dd", "fffbf2", "928a7e"],
            ["f9f3e8", "fcf7ee", "f7eedf", "f0e6d6", "fff8e6", "a48e72"]
        ] : [
            ["d4dce2", "dbe2e7", "d0d9e0", "bcc8d2", "e8eef2", "6c7c88"],
            ["e2e9ea", "e9eeef", "e0e7e8", "ced9db", "f4f8f8", "76868a"],
            ["eef2ef", "f4f6f3", "ecf0ec", "dae2dc", "fcfdf8", "849088"],
            ["f7f4ec", "fbf8f0", "f4eee2", "e8decc", "fffaec", "9c8e76"]
        ]
        let i = score < stops[1] ? 0 : (score < stops[2] ? 1 : 2)
        let t = (score - stops[i]) / (stops[i + 1] - stops[i])
        func mix(_ column: Int) -> Color {
            Color(lpHex: MoodColorScale.interpolateHex(
                colors[i][column], colors[i + 1][column], factor: t * t * (3 - 2 * t)
            ))
        }
        top = mix(0)
        middle = mix(1)
        bottom = mix(2)
        tint = mix(3)
        light = mix(4)
        line = mix(5)
    }
}

struct MoodSensoryCanvas: View {
    let scene: MoodScene
    let wash: MoodWash
    let score: Double
    let showCue: Bool
    let paused: Bool
    let sealedAt: Date
    let onScore: (Double) -> Void
    let onDragging: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragging = false
    @State private var lastTouch = Date.distantPast

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let x = width * (0.1 + 0.8 * CGFloat(score / 100))
            let y = proxy.size.height * (scene == .curtain ? 0.44 : 0.47)
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [wash.top, wash.middle, wash.bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
                TimelineView(.animation(minimumInterval: 1 / 30.0, paused: paused || reduceMotion)) { frame in
                    let seconds = reduceMotion ? 0 : frame.date.timeIntervalSinceReferenceDate
                    Canvas { context, size in
                        if scene == .curtain {
                            curtain(in: &context, size: size, x: x, time: seconds)
                        } else {
                            water(in: &context, size: size, x: x, y: y, time: seconds)
                        }
                        if !reduceMotion {
                            let sealAge = frame.date.timeIntervalSince(sealedAt)
                            let touchAge = frame.date.timeIntervalSince(lastTouch)
                            if sealAge < 1.25 || (scene == .water && touchAge < 1.25) {
                                ripple(in: &context, x: x, y: y, age: min(sealAge, touchAge))
                            }
                        }
                    }
                }
                if showCue {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                        Circle().fill(.white.opacity(0.78)).frame(width: 19, height: 19)
                            .overlay(Circle().stroke(wash.line.opacity(0.65)))
                            .shadow(color: .black.opacity(0.08), radius: 4)
                        Image(systemName: "chevron.right")
                    }
                    .font(.system(size: 11))
                    .foregroundColor(wash.line)
                    .position(x: x, y: y)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    let fraction = (Double(value.location.x / width) - 0.1) / 0.8
                    onScore((100 * min(1, max(0, fraction))).rounded())
                    if value.time.timeIntervalSince(lastTouch) > 0.32 { lastTouch = value.time }
                }
                .onEnded { lastTouch = $0.time })
            .onChange(of: dragging, perform: onDragging)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("心情分数，\(scene.rawValue)")
        .accessibilityValue("\(Int(score)) 分，\(MoodScene.descriptor(Int64(score)).label)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onScore(min(100, score + 1))
            case .decrement: onScore(max(0, score - 1))
            @unknown default: break
            }
        }
    }

    private func curtain(in ctx: inout GraphicsContext, size: CGSize, x: CGFloat, time: Double) {
        let w = size.width, h = size.height
        let rail: CGFloat = 64, hem = h * 0.88
        guard hem > rail else { return }
        let seamColor = wash.line.opacity(dragging ? 0.52 : 0.34)
        var track = Path()
        track.move(to: CGPoint(x: w * 0.03, y: rail))
        track.addLine(to: CGPoint(x: w * 0.97, y: rail))
        ctx.stroke(track, with: .color(wash.line.opacity(0.23)), lineWidth: 0.8)

        let glow = CGPoint(x: x * 0.56, y: h * 0.42)
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
            Gradient(colors: [wash.light.opacity(0.88), .clear]), center: glow, startRadius: 0, endRadius: w * 0.62
        ))
        let weights: [CGFloat] = [1.16, 0.90, 1.08, 0.94, 1.12, 0.90, 1.03, 0.87, 1.10, 0.90]
        let unit = (w - x) / weights.reduce(0, +)
        let colors = Gradient(colors: [wash.tint, wash.light, wash.tint, wash.line.opacity(0.19), wash.tint])
        var left = x
        func breeze(_ index: Int) -> CGFloat {
            guard !reduceMotion else { return 0 }
            return CGFloat(sin(time * 0.82 + Double(index) * 0.88)) * 5 * (1 - CGFloat(index) / 10)
        }
        for (i, weight) in weights.enumerated() {
            let right = left + unit * weight
            var fold = Path()
            fold.move(to: CGPoint(x: left, y: rail))
            fold.addLine(to: CGPoint(x: right, y: rail))
            fold.addQuadCurve(to: CGPoint(x: right + breeze(i + 1), y: hem),
                              control: CGPoint(x: right, y: h * 0.52))
            fold.addLine(to: CGPoint(x: left + breeze(i), y: hem))
            fold.addQuadCurve(to: CGPoint(x: left, y: rail), control: CGPoint(x: left, y: h * 0.52))
            fold.closeSubpath()
            ctx.fill(fold, with: .linearGradient(colors, startPoint: CGPoint(x: left, y: 0), endPoint: CGPoint(x: right, y: 0)))
            ctx.fill(Path(CGRect(x: left, y: rail - 1, width: 1.5, height: 4)), with: .color(seamColor))
            left = right
        }
        var seam = Path()
        seam.move(to: CGPoint(x: x, y: rail))
        seam.addQuadCurve(to: CGPoint(x: x + breeze(0), y: hem), control: CGPoint(x: x, y: h * 0.52))
        ctx.stroke(seam, with: .color(seamColor), lineWidth: dragging ? 1.5 : 1)
        ctx.fill(Path(CGRect(x: 0, y: h * 0.58, width: w, height: h * 0.42)), with: .linearGradient(
            Gradient(colors: [wash.bottom.opacity(0), wash.bottom]),
            startPoint: CGPoint(x: 0, y: h * 0.58), endPoint: CGPoint(x: 0, y: hem)
        ))
    }

    private func water(in ctx: inout GraphicsContext, size: CGSize, x: CGFloat, y: CGFloat, time: Double) {
        let w = size.width
        let center = CGPoint(x: x, y: y)
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
            Gradient(colors: [wash.light, .clear]), center: center, startRadius: 0, endRadius: w * 0.54
        ))
        let offsets: [CGFloat] = [0, 10, 23, 40]
        for (i, offset) in offsets.enumerated() {
            var wave = Path()
            let depth = Double(i)
            let strength = (dragging ? 11.0 : 6.2) * pow(0.65, depth)
            let phase = time * (1.7 - depth * 0.3)
            for step in 0...116 {
                let px = w * CGFloat(step) / 116
                let distance = Double(px - x)
                let scale = distance / Double(max(1, w * 0.135))
                let crest = cos(distance * (0.042 - depth * 0.006) - phase) * 0.55 + 0.45
                let swell = sin(Double(px) * 0.011 + time * 0.55 + depth) * 0.85
                let dy = swell - exp(-scale * scale / 2) * crest * strength
                let point = CGPoint(x: px, y: y + offset + CGFloat(dy))
                if step == 0 { wave.move(to: point) } else { wave.addLine(to: point) }
            }
            let ink = wash.line.opacity((dragging ? 0.64 : 0.46) * pow(0.57, depth))
            ctx.stroke(wave, with: .linearGradient(
                Gradient(colors: [.clear, ink, ink, .clear]),
                startPoint: CGPoint(x: 0, y: y), endPoint: CGPoint(x: w, y: y)
            ), lineWidth: i == 0 ? 1.25 : 0.9)
        }
        for i in 1...7 {
            let half = CGFloat(78 - 9 * i)
            let cx = x + CGFloat(sin(time * 0.7 + Double(i))) * 8
            let start = CGPoint(x: cx - half, y: y + CGFloat(i * 19))
            let end = CGPoint(x: cx + half, y: start.y)
            var glint = Path()
            glint.move(to: start)
            glint.addLine(to: end)
            ctx.stroke(glint, with: .linearGradient(Gradient(colors: [.clear, wash.light, .clear]),
                                                  startPoint: start, endPoint: end), lineWidth: 1.25)
        }
    }

    private func ripple(in ctx: inout GraphicsContext, x: CGFloat, y: CGFloat, age: Double) {
        let progress = min(1, max(0, age / 1.25))
        let r = CGFloat(12 + progress * 126)
        let ry = scene == .water ? r * 0.16 : r
        let ring = Path(ellipseIn: CGRect(x: x - r, y: y - ry, width: 2 * r, height: 2 * ry))
        ctx.stroke(ring, with: .color(wash.line.opacity(0.45 * (1 - progress))), lineWidth: 1.1)
    }
}
