import SwiftUI
import UIKit

/// Permanent singleton delegate for `UINavigationController.interactivePopGestureRecognizer`.
/// Using a permanent singleton prevents the classic UIKit/SwiftUI deadlock where a popped view's
/// coordinator deallocates (leaving `delegate == nil` on the root view controller), which causes
/// an accidental left-edge touch on the Home screen to lock ALL touches across the entire app!
final class InteractivePopGestureCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let shared = InteractivePopGestureCoordinator()

    weak var navigationController: UINavigationController?

    private override init() {
        super.init()
    }

    func attach(to nav: UINavigationController) {
        navigationController = nav
        guard let popGesture = nav.interactivePopGestureRecognizer else { return }
        popGesture.isEnabled = true
        if popGesture.delegate !== self {
            popGesture.delegate = self
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController else { return false }
        // NEVER start interactive pop on the root screen OR while another transition is in flight!
        return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Let left-edge back swipe win cleanly over horizontal scroll gestures without deadlocking vertical scrolls
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }
}

/// Re-enables UIKit's native left-edge swipe-to-go-back gesture safely without ever freezing touches.
struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PopGestureHostViewController {
        PopGestureHostViewController()
    }

    func updateUIViewController(_ uiViewController: PopGestureHostViewController, context: Context) {
        uiViewController.enableInteractivePop()
    }

    final class PopGestureHostViewController: UIViewController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableInteractivePop()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enableInteractivePop()
        }

        func enableInteractivePop() {
            guard let nav = navigationController else { return }
            InteractivePopGestureCoordinator.shared.attach(to: nav)
        }
    }
}

