import ObjectiveC
import SwiftUI
import UIKit

/// Associated per-`UINavigationController` delegate that preserves native left-edge
/// swipe-to-go-back (`interactivePopGestureRecognizer`) on pushed SwiftUI views that hide
/// the system navigation bar, while allowing individual screens (such as unsaved drafts)
/// to disable pop dynamically without risking root-stack freezes or dangling delegates.
private final class InteractivePopGate: NSObject, UIGestureRecognizerDelegate {
    private static let associationToken = NSObject()
    private static var associationKey: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(associationToken).toOpaque())
    }

    private weak var navigationController: UINavigationController?
    private let enabledByController = NSMapTable<UIViewController, NSNumber>.weakToStrongObjects()

    private init(navigationController: UINavigationController) {
        self.navigationController = navigationController
        super.init()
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

    func setEnabled(_ enabled: Bool, for controller: UIViewController) {
        enabledByController.setObject(NSNumber(value: enabled), forKey: controller)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController,
              nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil,
              let topVC = nav.topViewController
        else {
            return false
        }
        if let stored = enabledByController.object(forKey: topVC) {
            return stored.boolValue
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer is UIScreenEdgePanGestureRecognizer else { return false }
        return otherGestureRecognizer is UIPanGestureRecognizer
    }
}

private final class PopAnchorViewController: UIViewController {
    var isPopEnabled: Bool = true {
        didSet {
            if oldValue != isPopEnabled {
                applyPreference()
            }
        }
    }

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
        gate.setEnabled(isPopEnabled, for: entryVC)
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
            if current.parent === nav || nav.viewControllers.contains(where: { $0 === current }) {
                return current
            }
            cursor = current.parent
        }
        return nav.topViewController
    }
}

private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    let isEnabled: Bool

    func makeUIViewController(context: Context) -> PopAnchorViewController {
        let controller = PopAnchorViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.isPopEnabled = isEnabled
        return controller
    }

    func updateUIViewController(_ uiViewController: PopAnchorViewController, context: Context) {
        uiViewController.isPopEnabled = isEnabled
        uiViewController.applyPreference()
    }
}

extension View {
    /// Re-enables UIKit's native left-edge swipe-to-go-back gesture on pushed views that hide
    /// the system navigation bar (`.navigationBarHidden(true)` or `.toolbar(.hidden, for: .navigationBar)`).
    func interactivePopGesture(enabled: Bool = true) -> some View {
        background(
            InteractivePopGestureEnabler(isEnabled: enabled)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }
}
