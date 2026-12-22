import SwiftUI
import UIKit

/// Copies plain text to the iOS pasteboard with light haptic feedback.
/// Kept in this UIKit-importing file so `ChatMarkdownView` stays free of `UIKit` attribute scope collisions.
@MainActor
func copyTextToPasteboard(_ text: String) {
    UIPasteboard.general.string = text
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
}

/// Reference holder that reads the chat input bar's current window `minY` lazily on touch,
/// avoiding `GeometryReader` preference `@State` updates during keyboard animations.
final class ChatInputBarBoundsRef {
    weak var anchorView: UIView?

    @MainActor
    var windowMinY: CGFloat {
        guard let view = anchorView, view.window != nil else { return 0 }
        return view.convert(view.bounds, to: nil).minY
    }
}

struct ChatInputBarFrameAnchor: UIViewRepresentable {
    let boundsRef: ChatInputBarBoundsRef

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        boundsRef.anchorView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        boundsRef.anchorView = uiView
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        // Weak reference clears automatically on deallocation; keep anchor decoupled if view leaves hierarchy.
    }
}

/// UIKit pan gesture installer for `ChatView` enabling smooth left-to-right swipe-to-exit
/// from either the left screen edge or the message canvas without being swallowed by `UIScrollView`.
final class ChatExitSwipeController: UIViewController, UIGestureRecognizerDelegate {
    private static let leftEdgeThreshold: CGFloat = 36
    private static let commitDistanceThreshold: CGFloat = 64
    private static let commitVelocityThreshold: CGFloat = 450

    var isExitSwipeEnabled: Bool = false {
        didSet {
            panRecognizer?.isEnabled = isExitSwipeEnabled
            if !isExitSwipeEnabled {
                cancelActiveDragIfNeeded()
            }
        }
    }
    weak var inputBarBounds: ChatInputBarBoundsRef?
    var onDragChanged: (CGFloat) -> Void = { _ in }
    var onCommitExit: () -> Void = {}
    var onDragCancelled: () -> Void = {}

    private weak var attachedView: UIView?
    private weak var navigationControllerRef: UINavigationController?
    private var panRecognizer: UIPanGestureRecognizer?
    private var isTrackingExit = false

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            uninstall()
        } else {
            installIfNeeded()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        installIfNeeded()
    }

    func installIfNeeded() {
        let nav = resolveNavigationController()
        navigationControllerRef = nav
        guard let targetView = resolveHostView(in: nav) else { return }
        if attachedView === targetView, let pan = panRecognizer {
            pan.isEnabled = isExitSwipeEnabled
            return
        }
        uninstall()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delegate = self
        pan.isEnabled = isExitSwipeEnabled
        targetView.addGestureRecognizer(pan)
        attachedView = targetView
        panRecognizer = pan
    }

    func uninstall() {
        cancelActiveDragIfNeeded()
        if let pan = panRecognizer, let view = attachedView {
            view.removeGestureRecognizer(pan)
        }
        panRecognizer = nil
        attachedView = nil
    }

    private func cancelActiveDragIfNeeded() {
        guard isTrackingExit else { return }
        isTrackingExit = false
        onDragCancelled()
    }

    private func resolveNavigationController() -> UINavigationController? {
        if let nav = navigationController { return nav }
        var cursor = parent
        while let current = cursor {
            if let nav = current as? UINavigationController { return nav }
            if let nav = current.navigationController { return nav }
            cursor = current.parent
        }
        return nil
    }

    private func resolveHostView(in nav: UINavigationController?) -> UIView? {
        if let nav {
            var cursor: UIViewController? = self
            while let current = cursor {
                if current.parent === nav || nav.viewControllers.contains(where: { $0 === current }) {
                    return current.view
                }
                cursor = current.parent
            }
            if let rootVC = nav.viewControllers.first {
                return rootVC.view
            }
        }
        return parent?.view
    }

    private func isAtChatRoot() -> Bool {
        if let nav = navigationControllerRef {
            return nav.viewControllers.count <= 1 && nav.transitionCoordinator == nil
        }
        return true
    }

    private func startPoint(for pan: UIPanGestureRecognizer, in view: UIView?) -> CGPoint {
        let current = pan.location(in: view)
        let translation = pan.translation(in: view)
        return CGPoint(x: current.x - translation.x, y: current.y - translation.y)
    }

    private func isInsideExcludedBottomArea(_ recognizer: UIGestureRecognizer) -> Bool {
        let excludedBottomMinY = inputBarBounds?.windowMinY ?? 0
        guard excludedBottomMinY > 0 else { return false }
        let windowY: CGFloat
        if let pan = recognizer as? UIPanGestureRecognizer {
            windowY = startPoint(for: pan, in: nil).y
        } else {
            windowY = recognizer.location(in: nil).y
        }
        return windowY >= excludedBottomMinY
    }

    private func enclosingHorizontalScrollView(at point: CGPoint, in rootView: UIView) -> UIScrollView? {
        var cursor = rootView.hitTest(point, with: nil)
        while let current = cursor, current !== rootView {
            if let sv = current as? UIScrollView,
               !(sv is UITextView),
               sv.contentSize.width > sv.bounds.width + 1
            {
                return sv
            }
            cursor = current.superview
        }
        return nil
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panRecognizer,
              let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let hostView = pan.view,
              isExitSwipeEnabled,
              isAtChatRoot()
        else {
            return false
        }

        if isInsideExcludedBottomArea(pan) {
            return false
        }

        let startPoint = startPoint(for: pan, in: hostView)
        let isLeftEdge = startPoint.x <= Self.leftEdgeThreshold

        let velocity = pan.velocity(in: hostView)
        let translation = pan.translation(in: hostView)

        // Require strictly left-to-right horizontal intent.
        let movingRight = velocity.x > 0 || (velocity.x == 0 && translation.x > 0)
        guard movingRight else { return false }

        let dx = abs(velocity.x) > 1 ? abs(velocity.x) : abs(translation.x)
        let dy = abs(velocity.x) > 1 ? abs(velocity.y) : abs(translation.y)
        let slopeThreshold: CGFloat = isLeftEdge ? 0.85 : 1.25
        guard dx > dy * slopeThreshold else { return false }

        // If starting away from the left screen edge inside a horizontally scrollable
        // code block or table that still has room to scroll left, let the inner ScrollView win.
        if !isLeftEdge, let horizontalScroll = enclosingHorizontalScrollView(at: startPoint, in: hostView) {
            let minOffsetX = -horizontalScroll.adjustedContentInset.left
            if horizontalScroll.contentOffset.x > minOffsetX + 2 {
                return false
            }
        }

        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panRecognizer,
              isExitSwipeEnabled,
              isAtChatRoot(),
              !isInsideExcludedBottomArea(gestureRecognizer)
        else {
            return false
        }
        guard let scrollView = otherGestureRecognizer.view as? UIScrollView,
              !(scrollView is UITextView),
              otherGestureRecognizer === scrollView.panGestureRecognizer
        else {
            return false
        }

        let isHorizontalOnly = scrollView.contentSize.width > scrollView.bounds.width + 1
            && scrollView.contentSize.height <= scrollView.bounds.height + 1
        if isHorizontalOnly, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let startX = startPoint(for: pan, in: pan.view).x
            return startX <= Self.leftEdgeThreshold
        }
        return true
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let hostView = pan.view else { return }
        let translation = pan.translation(in: hostView)
        let velocity = pan.velocity(in: hostView)

        switch pan.state {
        case .began:
            isTrackingExit = true
            onDragChanged(max(0, translation.x))

        case .changed:
            guard isTrackingExit else { return }
            onDragChanged(max(0, translation.x))

        case .ended:
            guard isTrackingExit else { return }
            isTrackingExit = false
            let dx = translation.x
            let dy = abs(translation.y)
            let commitByDistance = dx >= Self.commitDistanceThreshold && dx > dy * 1.15
            let commitByFlick = velocity.x >= Self.commitVelocityThreshold && dx >= 24 && dx > dy
            if commitByDistance || commitByFlick {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onCommitExit()
            } else {
                onDragCancelled()
            }

        case .cancelled, .failed:
            cancelActiveDragIfNeeded()

        default:
            break
        }
    }
}

struct ChatExitSwipeAnchor: UIViewControllerRepresentable {
    let isEnabled: Bool
    let inputBarBounds: ChatInputBarBoundsRef
    let onDragChanged: (CGFloat) -> Void
    let onCommitExit: () -> Void
    let onDragCancelled: () -> Void

    func makeUIViewController(context: Context) -> ChatExitSwipeController {
        let controller = ChatExitSwipeController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        apply(to: controller)
        return controller
    }

    func updateUIViewController(_ uiViewController: ChatExitSwipeController, context: Context) {
        apply(to: uiViewController)
        uiViewController.installIfNeeded()
    }

    static func dismantleUIViewController(_ uiViewController: ChatExitSwipeController, coordinator: ()) {
        uiViewController.uninstall()
    }

    private func apply(to controller: ChatExitSwipeController) {
        controller.inputBarBounds = inputBarBounds
        controller.onDragChanged = onDragChanged
        controller.onCommitExit = onCommitExit
        controller.onDragCancelled = onDragCancelled
        controller.isExitSwipeEnabled = isEnabled
    }
}

/// Passively observes the enclosing `UIScrollView.panGestureRecognizer` (without modifying its delegate)
/// so pulling downward to read earlier chat messages reliably disables auto-follow.
struct ChatScrollUpObserver: UIViewRepresentable {
    let isHolding: Bool
    let onScrolledUp: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isHolding: isHolding, onScrolledUp: onScrolledUp)
    }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onAttach = { [weak coordinator = context.coordinator] scrollView in
            coordinator?.attach(to: scrollView)
        }
        view.onDetach = { [weak coordinator = context.coordinator] in
            coordinator?.detach()
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.isHolding = isHolding
        context.coordinator.onScrolledUp = onScrolledUp
        uiView.recheckScrollView()
    }

    static func dismantleUIView(_ uiView: ObserverView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ObserverView: UIView {
        var onAttach: ((UIScrollView) -> Void)?
        var onDetach: (() -> Void)?

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                onDetach?()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                recheckScrollView()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            recheckScrollView()
        }

        func recheckScrollView() {
            var cursor = superview
            while let current = cursor {
                if let sv = current as? UIScrollView {
                    onAttach?(sv)
                    return
                }
                cursor = current.superview
            }
        }
    }

    final class Coordinator: NSObject {
        var isHolding: Bool
        var onScrolledUp: () -> Void
        private weak var observedScrollView: UIScrollView?

        init(isHolding: Bool, onScrolledUp: @escaping () -> Void) {
            self.isHolding = isHolding
            self.onScrolledUp = onScrolledUp
        }

        func attach(to scrollView: UIScrollView) {
            guard observedScrollView !== scrollView else { return }
            detach()
            scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleScrollPan(_:)))
            observedScrollView = scrollView
        }

        func detach() {
            if let sv = observedScrollView {
                sv.panGestureRecognizer.removeTarget(self, action: #selector(handleScrollPan(_:)))
                observedScrollView = nil
            }
        }

        @objc private func handleScrollPan(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .changed, !isHolding else { return }
            if pan.translation(in: pan.view).y > 14 {
                onScrolledUp()
            }
        }
    }
}
