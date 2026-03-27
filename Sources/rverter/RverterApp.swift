import SwiftUI
import AppKit

// Shared state for file-open events
@Observable
final class AppState {
    static let shared = AppState()
    var pendingURLs: [URL] = []
}

class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        AppState.shared.pendingURLs.append(contentsOf: urls)
    }
}

@main
struct RverterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 700, height: 500)
    }
}
