import SwiftUI

/// Platform pieces the shared code needs but can't implement portably (WebKit
/// isn't on tvOS, and a build may leave it out on purpose). Each app target
/// compiles exactly one composition root that defines `Services.configured`
/// (`Sources/WebKit`, `Sources/NoWeb`, `Sources/TV`) and installs it at launch;
/// which implementations a build gets is decided by the folders it compiles.
struct Services {
    /// Short name of the composition, reported by the smoke test.
    var name: String
    var auth: TwitchAuthProviding
    var userAgent: UserAgentProviding
    /// nil: this build has no chat; the UI shows a placeholder.
    var chat: ChatProviding?

    /// Set once by the app's entry point, before any view or request.
    static var current = Services.plain

    /// No web engine: anonymous Twitch access, a fixed Safari user agent, no chat.
    static let plain = Services(name: "plain", auth: AnonymousTwitchAuth(),
                                userAgent: SafariUserAgent(), chat: nil)
}

/// The Twitch login whose `auth-token` is sent with stream resolution.
protocol TwitchAuthProviding {
    /// The current Twitch OAuth token, if logged in.
    @MainActor func token() async -> String?
    @MainActor func logout() async
    /// Whether this build can log in (has a `loginView`).
    var canLogIn: Bool { get }
    /// A page to log in on, or nil if this build can't log in.
    @MainActor func loginView() -> AnyView?
}

extension TwitchAuthProviding {
    @MainActor func isLoggedIn() async -> Bool { await token() != nil }
}

struct AnonymousTwitchAuth: TwitchAuthProviding {
    func token() async -> String? { nil }
    func logout() async {}
    var canLogIn: Bool { false }
    func loginView() -> AnyView? { nil }
}

/// Safari's user agent on this device, sent with Twitch API and playlist requests.
protocol UserAgentProviding {
    @MainActor func userAgent() async -> String
}

/// Mobile Safari's user agent, built from the OS version. A web engine can
/// report the exact one (see `WebKitUserAgent`).
struct SafariUserAgent: UserAgentProviding {
    static let string: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(v.majorVersion)_\(v.minorVersion) like Mac OS X) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) \(TwitchAPI.safariApplicationName)"
    }()

    func userAgent() async -> String { Self.string }
}

/// A stream's chat page, shown next to the player.
protocol ChatProviding {
    @MainActor func chatView(url: URL, betterTTV: Bool) -> AnyView
}

/// iOS chat settings, read by the WebKit chat view and the iOS Settings sheet.
/// tvOS has its own (`LegacyWebChat` keys, with TV defaults).
enum ChatSettings {
    /// Pure black chat background, for OLED phones (off by default).
    static let oledKey = "chat_oled"
}

/// A web view the debug server's `/eval` can run JavaScript in (the chat).
protocol DebugScriptTarget: AnyObject {
    var debugURL: String? { get }
    /// Run `body` as an async JS function body and return its JSON-able result.
    func debugEvaluate(_ body: String, completion: @escaping (Result<Any?, Error>) -> Void)
}
