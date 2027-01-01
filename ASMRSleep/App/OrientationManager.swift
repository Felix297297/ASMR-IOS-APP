import UIKit
import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundWebDAVDownloader.shared.handleBackgroundSessionEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@MainActor
final class OrientationManager: ObservableObject {
    static let shared = OrientationManager()

    @Published private(set) var isLandscapeDevice: Bool = false

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOrientationChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
    }

    @objc private func handleOrientationChange() {
        let orientation = UIDevice.current.orientation
        if orientation == .landscapeLeft || orientation == .landscapeRight {
            isLandscapeDevice = true
        } else if orientation == .portrait {
            isLandscapeDevice = false
        }
    }

    func setAllowedOrientations(_ mask: UIInterfaceOrientationMask, preferred: UIInterfaceOrientationMask? = nil) {
        AppDelegate.orientationLock = mask

        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            return
        }

        if let preferred {
            let geometryPreferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: preferred)
            windowScene.requestGeometryUpdate(geometryPreferences) { _ in }
        }

        for window in windowScene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }
}
