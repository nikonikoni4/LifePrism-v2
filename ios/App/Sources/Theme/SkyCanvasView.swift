import SwiftUI

/// Native SwiftUI procedural sky, layered mountains, pine ridge, water shimmer, and sailboat
/// faithful to the V3 iOS prototype & Windows `Landscape` across dawn/day/dusk/night phases.
struct SkyCanvasView: View {
    let phase: DayPhase

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 0, h > 0 else { return }

            let c = SkyColors(phase: phase)
            let rect = CGRect(origin: .zero, size: size)

            // 1. Sky gradient
            context.fill(
                Path(rect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: c.sky0, location: 0.0),
                        .init(color: c.sky1, location: 0.34),
                        .init(color: c.sky2, location: 0.60),
                        .init(color: c.fog, location: 1.0),
                    ]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: h)
                )
            )

            // 2. Sun / moon glow & disc
            let sunCenter = CGPoint(x: w * 0.64, y: h * 0.32)
            let haloRadius = max(w, h) * 0.62
            let haloRect = CGRect(
                x: sunCenter.x - haloRadius,
                y: sunCenter.y - haloRadius,
                width: haloRadius * 2,
                height: haloRadius * 2
            )
            context.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: c.halo0, location: 0.0),
                        .init(color: c.halo1, location: 0.38),
                        .init(color: .clear, location: 1.0),
                    ]),
                    center: sunCenter,
                    startRadius: 4,
                    endRadius: haloRadius
                )
            )

            let discRadius: CGFloat = 17
            context.fill(
                Path(ellipseIn: CGRect(
                    x: sunCenter.x - discRadius,
                    y: sunCenter.y - discRadius,
                    width: discRadius * 2,
                    height: discRadius * 2
                )),
                with: .color(c.sunDisc)
            )

            // 3. Far mountain ridges
            drawRidge(
                in: &context,
                size: size,
                points: [(0, 0.22), (0.14, 0.30), (0.28, 0.42), (0.40, 0.33), (0.50, 0.27), (0.64, 0.46), (0.77, 0.30), (0.88, 0.20), (1.0, 0.18)],
                baseFraction: 0.60,
                topColor: c.ridge1Top,
                bottomColor: c.ridge1Bottom
            )
            drawRidge(
                in: &context,
                size: size,
                points: [(0, 0.34), (0.18, 0.44), (0.33, 0.46), (0.43, 0.38), (0.61, 0.54), (0.78, 0.37), (0.93, 0.29), (1.0, 0.34)],
                baseFraction: 0.62,
                topColor: c.ridge2Top,
                bottomColor: c.ridge2Bottom
            )
            drawRidge(
                in: &context,
                size: size,
                points: [(0, 0.35), (0.15, 0.50), (0.32, 0.54), (0.58, 0.59), (0.76, 0.50), (0.87, 0.36), (1.0, 0.27)],
                baseFraction: 0.65,
                topColor: c.ridge3Top,
                bottomColor: c.ridge3Bottom
            )

            // 4. Water plane & sun reflection
            let waterY = h * 0.60
            let waterRect = CGRect(x: 0, y: waterY, width: w, height: h - waterY)
            context.fill(
                Path(waterRect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: c.water0, location: 0.0),
                        .init(color: c.water1, location: 0.40),
                        .init(color: c.fog, location: 1.0),
                    ]),
                    startPoint: CGPoint(x: 0, y: waterY),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )

            let reflectRect = CGRect(x: sunCenter.x - 105, y: waterY, width: 210, height: h - waterY)
            context.fill(
                Path(reflectRect),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: c.reflect, location: 0.0),
                        .init(color: .clear, location: 1.0),
                    ]),
                    center: CGPoint(x: sunCenter.x, y: waterY + 2),
                    startRadius: 2,
                    endRadius: 105
                )
            )

            // Subtle deterministic water ripples
            for i in 0..<26 {
                let frac = CGFloat(i) / 26.0
                let ry = waterY + 5 + frac * frac * (h - waterY) * 0.72
                let rx = sunCenter.x + sin(CGFloat(i) * 2.3) * 34 - 12
                let rw: CGFloat = 10 + CGFloat((i * 7) % 18)
                var line = Path()
                line.move(to: CGPoint(x: rx, y: ry))
                line.addLine(to: CGPoint(x: rx + rw, y: ry))
                context.stroke(line, with: .color(c.ripple), lineWidth: 0.9)
            }

            // 5. Foreground framing banks
            drawRidge(
                in: &context,
                size: size,
                points: [(0, 0.44), (0.14, 0.56), (0.35, 0.62), (0.56, 0.72), (0.76, 0.67), (0.89, 0.52), (1.0, 0.43)],
                baseFraction: 0.74,
                topColor: c.ridge4Top,
                bottomColor: c.ridge4Bottom
            )
            drawRidge(
                in: &context,
                size: size,
                points: [(0, 0.54), (0.16, 0.70), (0.36, 0.78), (0.55, 0.99), (0.72, 0.98), (0.84, 0.70), (1.0, 0.50)],
                baseFraction: 0.96,
                topColor: c.ridge5Top,
                bottomColor: c.ridge5Bottom
            )

            // 6. Sailboat silhouette on lake
            let shipX = w * 0.595
            let shipY = h * 0.665
            var hull = Path()
            hull.move(to: CGPoint(x: shipX - 11, y: shipY - 1))
            hull.addLine(to: CGPoint(x: shipX + 10, y: shipY - 1))
            hull.addLine(to: CGPoint(x: shipX + 6, y: shipY + 2))
            hull.addLine(to: CGPoint(x: shipX - 7, y: shipY + 2))
            hull.closeSubpath()
            context.fill(hull, with: .color(c.shipHull))

            var mast = Path()
            mast.move(to: CGPoint(x: shipX + 1, y: shipY))
            mast.addLine(to: CGPoint(x: shipX + 1, y: shipY - 21))
            context.stroke(mast, with: .color(c.shipHull), lineWidth: 0.9)

            var leftSail = Path()
            leftSail.move(to: CGPoint(x: shipX - 9, y: shipY - 2.5))
            leftSail.addQuadCurve(
                to: CGPoint(x: shipX, y: shipY - 20.5),
                control: CGPoint(x: shipX - 1, y: shipY - 14)
            )
            leftSail.addLine(to: CGPoint(x: shipX, y: shipY - 2.5))
            leftSail.closeSubpath()
            context.fill(leftSail, with: .color(c.sailMain))

            var rightSail = Path()
            rightSail.move(to: CGPoint(x: shipX + 2.5, y: shipY - 18))
            rightSail.addLine(to: CGPoint(x: shipX + 9, y: shipY - 2.5))
            rightSail.addLine(to: CGPoint(x: shipX + 2.5, y: shipY - 2.5))
            rightSail.closeSubpath()
            context.fill(rightSail, with: .color(Color(lpHex: "#fcfbf0")))

            // 7. Soft mist fade at bottom & left readability veil for the date hero
            let mistRect = CGRect(x: 0, y: h * 0.66, width: w, height: h * 0.34)
            context.fill(
                Path(mistRect),
                with: .linearGradient(
                    Gradient(colors: [.clear, c.fog]),
                    startPoint: CGPoint(x: 0, y: h * 0.66),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )

            context.fill(
                Path(rect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: c.leftVeil.opacity(0.86), location: 0.0),
                        .init(color: c.leftVeil.opacity(0.62), location: 0.25),
                        .init(color: .clear, location: 0.62),
                    ]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: w, y: 0)
                )
            )
        }
        .allowsHitTesting(false)
    }

    private func drawRidge(
        in context: inout GraphicsContext,
        size: CGSize,
        points: [(CGFloat, CGFloat)],
        baseFraction: CGFloat,
        topColor: Color,
        bottomColor: Color
    ) {
        guard points.count >= 2 else { return }
        let w = size.width
        let h = size.height
        let baseY = h * baseFraction

        var path = Path()
        path.move(to: CGPoint(x: 0, y: baseY))
        path.addLine(to: CGPoint(x: points[0].0 * w, y: points[0].1 * h))
        for i in 1..<points.count {
            let prev = CGPoint(x: points[i - 1].0 * w, y: points[i - 1].1 * h)
            let curr = CGPoint(x: points[i].0 * w, y: points[i].1 * h)
            let midX = (prev.x + curr.x) * 0.5
            path.addCurve(
                to: curr,
                control1: CGPoint(x: midX, y: prev.y),
                control2: CGPoint(x: midX, y: curr.y)
            )
        }
        path.addLine(to: CGPoint(x: w, y: baseY))
        path.closeSubpath()

        let minY = (points.map(\.1).min() ?? 0.2) * h
        context.fill(
            path,
            with: .linearGradient(
                Gradient(colors: [topColor, bottomColor]),
                startPoint: CGPoint(x: 0, y: minY),
                endPoint: CGPoint(x: 0, y: baseY)
            )
        )
    }
}

private struct SkyColors {
    let sky0: Color
    let sky1: Color
    let sky2: Color
    let fog: Color
    let halo0: Color
    let halo1: Color
    let sunDisc: Color
    let ridge1Top: Color
    let ridge1Bottom: Color
    let ridge2Top: Color
    let ridge2Bottom: Color
    let ridge3Top: Color
    let ridge3Bottom: Color
    let water0: Color
    let water1: Color
    let reflect: Color
    let ripple: Color
    let ridge4Top: Color
    let ridge4Bottom: Color
    let ridge5Top: Color
    let ridge5Bottom: Color
    let shipHull: Color
    let sailMain: Color
    let leftVeil: Color

    init(phase: DayPhase) {
        switch phase {
        case .day:
            sky0 = Color(lpHex: "#ccdedd")
            sky1 = Color(lpHex: "#f7ede1")
            sky2 = Color(lpHex: "#f6f1e9")
            fog = Color(lpHex: "#f4f5f3")
            halo0 = Color(lpHex: "#fff1c5")
            halo1 = Color(lpHex: "#ffe6c5").opacity(0.65)
            sunDisc = Color(lpHex: "#fffdf3")
            ridge1Top = Color(lpHex: "#9ab2b5").opacity(0.62)
            ridge1Bottom = Color(lpHex: "#f4eeea")
            ridge2Top = Color(lpHex: "#9ebfc4")
            ridge2Bottom = Color(lpHex: "#f4f1e9")
            ridge3Top = Color(lpHex: "#7c9eae")
            ridge3Bottom = Color(lpHex: "#ebeff0")
            water0 = Color(lpHex: "#e6edef")
            water1 = Color(lpHex: "#d8e3e7")
            reflect = Color(lpHex: "#fff0d7")
            ripple = Color.white.opacity(0.50)
            ridge4Top = Color(lpHex: "#4f7d87")
            ridge4Bottom = Color(lpHex: "#b3c8ce")
            ridge5Top = Color(lpHex: "#3b666e")
            ridge5Bottom = Color(lpHex: "#b0c6cf")
            shipHull = Color(lpHex: "#4a6874")
            sailMain = Color(lpHex: "#bc835d")
            leftVeil = Color(lpHex: "#f4f5f3")
        case .dawn:
            sky0 = Color(lpHex: "#c4cce3")
            sky1 = Color(lpHex: "#f7dcd8")
            sky2 = Color(lpHex: "#fff0dc")
            fog = Color(lpHex: "#f6f4f7")
            halo0 = Color(lpHex: "#fff2cc")
            halo1 = Color(lpHex: "#ffe0c6").opacity(0.76)
            sunDisc = Color(lpHex: "#fff9ef")
            ridge1Top = Color(lpHex: "#a396b1").opacity(0.58)
            ridge1Bottom = Color(lpHex: "#ffe7de")
            ridge2Top = Color(lpHex: "#a9b2c8")
            ridge2Bottom = Color(lpHex: "#fbefec")
            ridge3Top = Color(lpHex: "#8594b0")
            ridge3Bottom = Color(lpHex: "#f7efec")
            water0 = Color(lpHex: "#f9e5dc")
            water1 = Color(lpHex: "#dde1ef")
            reflect = Color(lpHex: "#fff1d6")
            ripple = Color.white.opacity(0.55)
            ridge4Top = Color(lpHex: "#667e9b")
            ridge4Bottom = Color(lpHex: "#cecfe0")
            ridge5Top = Color(lpHex: "#4d617b")
            ridge5Bottom = Color(lpHex: "#b5c6d7")
            shipHull = Color(lpHex: "#55647c")
            sailMain = Color(lpHex: "#c4846b")
            leftVeil = Color(lpHex: "#f6f4f7")
        case .dusk:
            sky0 = Color(lpHex: "#c6b5c9")
            sky1 = Color(lpHex: "#f6b798")
            sky2 = Color(lpHex: "#ffdfb7")
            fog = Color(lpHex: "#f8f2ee")
            halo0 = Color(lpHex: "#ffdf83")
            halo1 = Color(lpHex: "#ffb362").opacity(0.66)
            sunDisc = Color(lpHex: "#fff1bd")
            ridge1Top = Color(lpHex: "#a5727c").opacity(0.56)
            ridge1Bottom = Color(lpHex: "#ffddbd")
            ridge2Top = Color(lpHex: "#ac8390")
            ridge2Bottom = Color(lpHex: "#f8c9af")
            ridge3Top = Color(lpHex: "#736886")
            ridge3Bottom = Color(lpHex: "#f8cbbb")
            water0 = Color(lpHex: "#ffd6b4")
            water1 = Color(lpHex: "#e6bdb8")
            reflect = Color(lpHex: "#fff1a8")
            ripple = Color(lpHex: "#fff8e8").opacity(0.6)
            ridge4Top = Color(lpHex: "#645c75")
            ridge4Bottom = Color(lpHex: "#d3a6a7")
            ridge5Top = Color(lpHex: "#423856")
            ridge5Bottom = Color(lpHex: "#b88d93")
            shipHull = Color(lpHex: "#5b485a")
            sailMain = Color(lpHex: "#cb7c5a")
            leftVeil = Color(lpHex: "#f8f2ee")
        case .night:
            sky0 = Color(lpHex: "#14283e")
            sky1 = Color(lpHex: "#3a4d66")
            sky2 = Color(lpHex: "#2a4155")
            fog = Color(lpHex: "#171e26")
            halo0 = Color(lpHex: "#aabed5").opacity(0.45)
            halo1 = Color(lpHex: "#7197b3").opacity(0.22)
            sunDisc = Color(lpHex: "#faf1dc")
            ridge1Top = Color(lpHex: "#62768d")
            ridge1Bottom = Color(lpHex: "#3a495c")
            ridge2Top = Color(lpHex: "#435d74")
            ridge2Bottom = Color(lpHex: "#344659")
            ridge3Top = Color(lpHex: "#2b485f")
            ridge3Bottom = Color(lpHex: "#293c4f")
            water0 = Color(lpHex: "#344b5e")
            water1 = Color(lpHex: "#223647")
            reflect = Color(lpHex: "#faebcf").opacity(0.22)
            ripple = Color(lpHex: "#c9e4ef").opacity(0.18)
            ridge4Top = Color(lpHex: "#173849")
            ridge4Bottom = Color(lpHex: "#243b49")
            ridge5Top = Color(lpHex: "#122d40")
            ridge5Bottom = Color(lpHex: "#1c3242")
            shipHull = Color(lpHex: "#b6c3cb")
            sailMain = Color(lpHex: "#edb798")
            leftVeil = Color(lpHex: "#171e26")
        }
    }
}
