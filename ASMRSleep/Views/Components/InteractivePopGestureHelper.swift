import SwiftUI
import UIKit

/// Re-enables UIKit's native left-edge swipe-to-go-back gesture even when SwiftUI hides the navigation bar.
struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> PopGestureHostViewController {
        let vc = PopGestureHostViewController()
        vc.gestureDelegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: PopGestureHostViewController, context: Context) {
        uiViewController.enableInteractivePop()
    }

    final class PopGestureHostViewController: UIViewController {
        weak var gestureDelegate: Coordinator?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableInteractivePop()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enableInteractivePop()
        }

        func enableInteractivePop() {
            guard let nav = navigationController,
                  let popGesture = nav.interactivePopGestureRecognizer else {
                return
            }
            gestureDelegate?.navigationController = nav
            popGesture.isEnabled = true
            popGesture.delegate = gestureDelegate
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var navigationController: UINavigationController?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = navigationController else { return false }
            return nav.viewControllers.count > 1
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}
