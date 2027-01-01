import SwiftUI

@main
struct ASMRSleepApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    @StateObject private var libraryStore = LibraryStore()
    @StateObject private var syncEngine = AudioVideoSyncEngine()

    init() {
        CrashLogger.install()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(libraryStore)
                .environmentObject(syncEngine)
                .preferredColorScheme(.dark)
        }
    }
}
