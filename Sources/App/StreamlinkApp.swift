import SwiftUI

@main
struct StreamlinkApp: App {
    init() {
        // The target's composition root (WebKit or NoWeb) picks the implementations.
        Services.current = .configured
        AudioSession.activate()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
