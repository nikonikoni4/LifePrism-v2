import SwiftUI
import UIKit

/// UIKit gesture layer for the blank Time Block track inside `ScrollView`.
/// - Single tap fires `onTap(localY)` immediately without blocking vertical scrolling.
/// - Holding still for `minimumPressDuration` (0.25s) locks the enclosing `UIScrollView`,
///   tracks vertical drag in local coordinates, and restores scrolling on lift/cancel.
/// - Normal vertical swipes immediately fail the long-press recognizer (`allowableMovement = 10`)
///   so native `UIScrollView` panning works smoothly across the entire timeline.
struct TimelineBlankLaneSurface: UIViewRepresentable {
    let onTap: (CGFloat) -> Void
    let onLongPressDragChanged: (CGFloat, CGFloat) -> Void
    let onLongPressDragEnded: (Bool) -> Void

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
        longPress.minimumPressDuration = 0.25
        longPress.allowableMovement = 10
        longPress.cancelsTouchesInView = false
        longPress.delegate = context.coordinator
        view.addGestureRecognizer(longPress)
        context.coordinator.longPressRecognizer = longPress

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.require(toFail: longPress)
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        context.coordinator.tapRecognizer = tap

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.restoreScrollIfNeeded()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TimelineBlankLaneSurface
        weak var longPressRecognizer: UILongPressGestureRecognizer?
        weak var tapRecognizer: UITapGestureRecognizer?
        private weak var lockedScrollView: UIScrollView?
        private var isDragging = false
        private var anchorY: CGFloat = 0

        init(parent: TimelineBlankLaneSurface) {
            self.parent = parent
        }

        func restoreScrollIfNeeded() {
            if let sv = lockedScrollView {
                sv.isScrollEnabled = true
                lockedScrollView = nil
            }
            isDragging = false
        }

        private func findEnclosingScrollView(from view: UIView?) -> UIScrollView? {
            var cursor = view?.superview
            while let current = cursor {
                if let sv = current as? UIScrollView {
                    return sv
                }
                cursor = current.superview
            }
            return nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if let sv = findEnclosingScrollView(from: gestureRecognizer.view),
               sv.isDragging || sv.isDecelerating
            {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow UIScrollView's pan gesture to run freely while we are not actively dragging a long-press selection.
            if !isDragging && otherGestureRecognizer is UIPanGestureRecognizer {
                return true
            }
            return false
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, !isDragging, let view = recognizer.view else { return }
            if let sv = findEnclosingScrollView(from: view), sv.isDragging || sv.isDecelerating {
                return
            }
            let pt = recognizer.location(in: view)
            parent.onTap(pt.y)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let pt = recognizer.location(in: view)

            switch recognizer.state {
            case .began:
                isDragging = true
                anchorY = pt.y
                if let sv = findEnclosingScrollView(from: view) {
                    lockedScrollView = sv
                    sv.isScrollEnabled = false
                }
                let feedback = UIImpactFeedbackGenerator(style: .light)
                feedback.impactOccurred()
                parent.onLongPressDragChanged(anchorY, pt.y)

            case .changed:
                guard isDragging else { return }
                parent.onLongPressDragChanged(anchorY, pt.y)

            case .ended:
                guard isDragging else { return }
                restoreScrollIfNeeded()
                parent.onLongPressDragEnded(false)

            case .cancelled, .failed:
                guard isDragging else { return }
                restoreScrollIfNeeded()
                parent.onLongPressDragEnded(true)

            default:
                break
            }
        }
    }
}
