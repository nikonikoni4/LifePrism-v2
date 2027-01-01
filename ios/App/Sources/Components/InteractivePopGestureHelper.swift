import ObjectiveC
import SwiftUI
import UIKit

enum BackSwipePolicy {
    case pop
    case handle(() -> Void)
    case blocked
}

/// One delegate per navigation stack. UIKit owns ordinary interactive transitions.
/// Only internal navigation and draft confirmation need a separate edge action.
@MainActor
private final class InteractivePopGate: NSObject, UIGestureRecognizerDelegate {
    private static let associationToken = NSObject()
    private static var associationKey: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(associationToken).toOpaque())
    }

    private weak var navigationController: UINavigationController?
    private let anchors = NSMapTable<UIViewController, PopAnchorViewController>.weakToWeakObjects()
    private let actionEdge = UIScreenEdgePanGestureRecognizer()
    private weak var startedOn: PopAnchorViewController?

    private init(navigationController: UINavigationController) {
        self.navigationController = navigationController
        super.init()
        actionEdge.edges = .left
        actionEdge.delegate = self
        actionEdge.addTarget(self, action: #selector(handleEdge(_:)))
        navigationController.view.addGestureRecognizer(actionEdge)
    }

    static func install(on nav: UINavigationController) -> InteractivePopGate {
        let gate: InteractivePopGate
        if let existing = objc_getAssociatedObject(nav, associationKey) as? InteractivePopGate {
            gate = existing
        } else {
            gate = InteractivePopGate(navigationController: nav)
            objc_setAssociatedObject(nav, associationKey, gate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        nav.interactivePopGestureRecognizer?.isEnabled = true
        nav.interactivePopGestureRecognizer?.delegate = gate
        return gate
    }

    func register(_ anchor: PopAnchorViewController, for controller: UIViewController) {
        anchors.setObject(anchor, forKey: controller)
    }

    private var activeEntry: UIViewController? {
        guard let nav = navigationController,
              nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil,
              nav.presentedViewController == nil,
              let top = nav.topViewController, top.presentedViewController == nil
        else { return nil }
        return top
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let top = activeEntry else { return false }
        guard let anchor = anchors.object(forKey: top) else {
            // Ordinary system headers do not register an anchor. Never bypass a
            // custom header's draft checks while SwiftUI is replacing its anchor.
            return gestureRecognizer !== actionEdge && navigationController?.isNavigationBarHidden == false
        }
        switch anchor.policy {
        case .pop: return gestureRecognizer !== actionEdge
        case .blocked: return false
        case .handle:
            guard gestureRecognizer === actionEdge else { return false }
            startedOn = anchor
            return true
        }
    }

    @objc private func handleEdge(_ pan: UIScreenEdgePanGestureRecognizer) {
        switch pan.state {
        case .ended:
            defer { startedOn = nil }
            guard let top = activeEntry, let anchor = startedOn,
                  anchor === anchors.object(forKey: top),
                  case .handle(let action) = anchor.policy else { return }
            let delta = pan.translation(in: pan.view)
            let fast = delta.x > 36 && pan.velocity(in: pan.view).x > 650
            guard delta.x > abs(delta.y), delta.x >= 90 || fast else { return }
            action()
        case .cancelled, .failed: startedOn = nil
        default: break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer is UIScreenEdgePanGestureRecognizer,
              !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer) else { return false }
        return otherGestureRecognizer is UIPanGestureRecognizer
    }
}

private final class PopAnchorViewController: UIViewController {
    var policy: BackSwipePolicy = .blocked

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        applyPreference()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyPreference()
        DispatchQueue.main.async { [weak self] in
            self?.applyPreference()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyPreference()
        DispatchQueue.main.async { [weak self] in
            self?.applyPreference()
        }
    }

    func applyPreference() {
        guard let nav = resolveNavigationController(),
              let entryVC = resolveStackEntry(in: nav)
        else { return }
        let gate = InteractivePopGate.install(on: nav)
        gate.register(self, for: entryVC)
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

    private func resolveStackEntry(in nav: UINavigationController) -> UIViewController? {
        var cursor: UIViewController? = self
        while let current = cursor {
            if nav.viewControllers.contains(where: { $0 === current }) {
                return current
            }
            cursor = current.parent
        }
        // An outgoing view must never overwrite the next screen's draft protection.
        return nil
    }
}

private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    let policy: BackSwipePolicy

    func makeUIViewController(context: Context) -> PopAnchorViewController {
        let controller = PopAnchorViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.policy = policy
        return controller
    }

    func updateUIViewController(_ uiViewController: PopAnchorViewController, context: Context) {
        uiViewController.policy = policy
        uiViewController.applyPreference()
    }

    static func dismantleUIViewController(_ controller: PopAnchorViewController, coordinator: ()) {
        controller.policy = .blocked
    }
}

extension View {
    func confirmDiscard(_ presented: Binding<Bool>, discard: @escaping () -> Void) -> some View {
        alert("放弃未保存的修改？", isPresented: presented) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃修改", role: .destructive, action: discard)
        }
    }

    /// A pushed page with a custom header always gets a back policy along with it.
    func customBackNavigation(_ policy: BackSwipePolicy = .pop) -> some View {
        self.toolbar(.hidden, for: .navigationBar)
            .background(
                InteractivePopGestureEnabler(policy: policy)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
    }
}
