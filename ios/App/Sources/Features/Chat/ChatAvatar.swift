import SwiftUI

/// Same scarf, paper-white cat and sea colours as the desktop ChatAvatar.
struct ChatAvatar: View {
    let size: CGFloat

    var body: some View {
        Canvas { canvas, frame in
            canvas.scaleBy(x: frame.width / 80, y: frame.height / 80)
            func color(_ hex: String) -> GraphicsContext.Shading { .color(Color(lpHex: hex)) }
            canvas.fill(Path(CGRect(x: 0, y: 0, width: 80, height: 80)), with: .linearGradient(
                Gradient(colors: [Color(lpHex: "#b8dbdf"), Color(lpHex: "#5791a6")]),
                startPoint: .zero, endPoint: CGPoint(x: 68, y: 76)))
            canvas.fill(Path(ellipseIn: CGRect(x: 8, y: 48, width: 63, height: 66)), with: color("#f9e6c8"))
            canvas.fill(Path(ellipseIn: CGRect(x: 14, y: 46, width: 46, height: 21)), with: color("#f29050"))
            var head = Path()
            head.move(to: CGPoint(x: 15, y: 39))
            head.addQuadCurve(to: CGPoint(x: 20, y: 13), control: CGPoint(x: 14, y: 23))
            head.addQuadCurve(to: CGPoint(x: 37, y: 23), control: CGPoint(x: 22, y: 9))
            head.addLine(to: CGPoint(x: 47, y: 23))
            head.addQuadCurve(to: CGPoint(x: 62, y: 18), control: CGPoint(x: 60, y: 15))
            head.addLine(to: CGPoint(x: 64, y: 37))
            head.addCurve(to: CGPoint(x: 15, y: 39), control1: CGPoint(x: 84, y: 65), control2: CGPoint(x: -3, y: 74))
            canvas.fill(head, with: color("#fff5e4"))
            for x in [CGFloat(27), CGFloat(50)] {
                canvas.fill(Path(ellipseIn: CGRect(x: x, y: 39, width: 5, height: 7)), with: color("#273c48"))
                canvas.fill(Path(ellipseIn: CGRect(x: x + (x < 40 ? -7 : 3), y: 47, width: 8, height: 4)), with: color("#f4af90"))
            }
            canvas.fill(Path(ellipseIn: CGRect(x: 38, y: 44, width: 5, height: 3)), with: color("#935b54"))
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}
