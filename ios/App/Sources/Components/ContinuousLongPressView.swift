import SwiftUI
import UIKit

/// Transparent UIKit overlay recognizer guaranteeing a single press takes strictly one path:
/// - Short tap (< 0.35s) fires `onTap` without starting audio.
/// - Hold (>= 0.35s) fires `onLongPressBegin`, continuously tracks upward finger drag
///   (passing `isInCancelZone = (startY - currentY >= cancelThresholdPoints)`), and finishes
///   with `onLongPressEnd(cancelled:)` without ever triggering `onTap`.
/// Used on both the Home bottom-center "聊天" pod AND the full Chat canvas.
struct ContinuousLongPressSurface: UIViewRepresentable {
    let longPressEnabled: Bool
    let minimumPressDuration: TimeInterval
    let cancelThresholdPoints: CGFloat
    let onTap: (() -> Void)?
    let onLongPressBegin: () -> Void
    let onCancelZoneChanged: (Bool) -> Void
    let onLongPressEnd: (Bool) -> Void

    init(
        longPressEnabled: Bool = true,
        minimumPressDuration: TimeInterval = 0.35,
        cancelThresholdPoints: CGFloat = 64,
        onTap: (() -> Void)? = nil,
        onLongPressBegin: @escaping () -> Void,
        onCancelZoneChanged: @escaping (Bool) -> Void,
        onLongPressEnd: @escaping (Bool) -> Void
    ) {
        self.longPressEnabled = longPressEnabled
        self.minimumPressDuration = minimumPressDuration
        self.cancelThresholdPoints = cancelThresholdPoints
        self.onTap = onTap
        self.onLongPressBegin = onLongPressBegin
        self.onCancelZoneChanged = onCancelZoneChanged
        self.onLongPressEnd = onLongPressEnd
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = minimumPressDuration
        longPress.allowableMovement = 20
        longPress.cancelsTouchesInView = true
        longPress.isEnabled = longPressEnabled
        view.addGestureRecognizer(longPress)
        context.coordinator.longPressRecognizer = longPress

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.isEnabled = (onTap != nil)
        if longPressEnabled {
            tap.require(toFail: longPress)
        }
        view.addGestureRecognizer(tap)
        context.coordinator.tapRecognizer = tap

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.longPressRecognizer?.isEnabled = longPressEnabled
        context.coordinator.longPressRecognizer?.minimumPressDuration = minimumPressDuration
        context.coordinator.tapRecognizer?.isEnabled = (onTap != nil)
    }

    final class Coordinator: NSObject {
        var parent: ContinuousLongPressSurface
        weak var longPressRecognizer: UILongPressGestureRecognizer?
        weak var tapRecognizer: UITapGestureRecognizer?

        private var isHolding = false
        private var startY: CGFloat = 0
        private var currentInCancelZone = false

        init(parent: ContinuousLongPressSurface) {
            self.parent = parent
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, !isHolding else { return }
            parent.onTap?()
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            let windowPoint = recognizer.location(in: nil)
            switch recognizer.state {
            case .began:
                isHolding = true
                startY = windowPoint.y
                currentInCancelZone = false
                parent.onLongPressBegin()
            case .changed:
                guard isHolding else { return }
                let dragUpDistance = startY - windowPoint.y
                let inCancel = dragUpDistance >= parent.cancelThresholdPoints
                if inCancel != currentInCancelZone {
                    currentInCancelZone = inCancel
                    parent.onCancelZoneChanged(inCancel)
                }
            case .ended:
                guard isHolding else { return }
                let dragUpDistance = startY - windowPoint.y
                let cancelled = currentInCancelZone || (dragUpDistance >= parent.cancelThresholdPoints)
                isHolding = false
                currentInCancelZone = false
                parent.onLongPressEnd(cancelled)
            case .cancelled, .failed:
                guard isHolding else { return }
                isHolding = false
                currentInCancelZone = false
                parent.onLongPressEnd(true)
            default:
                break
            }
        }
    }
}
