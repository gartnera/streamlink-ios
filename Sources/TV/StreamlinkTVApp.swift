import SwiftUI

@main
struct StreamlinkTVApp: App {
    init() {
        Services.current = .configured
        AudioSession.activate()
    }

    var body: some Scene {
        WindowGroup {
            TVContentView()
        }
    }
}
