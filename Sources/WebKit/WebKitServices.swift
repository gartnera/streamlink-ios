import SwiftUI
import WebKit

/// Reads the Twitch `auth-token` cookie from the webview cookie store shared by
/// the in-app chat view. When the user logs into Twitch there (to chat), the
/// cookie becomes available and is sent with Twitch API calls for authenticated
/// stream resolution — no Safari cookie sharing needed (iOS forbids that anyway).
///
/// Its methods are `@MainActor` (from the protocol): `WKWebsiteDataStore`/WebKit
/// must be first touched on the main thread, or WebKit's one-time init traps
/// (EXC_BREAKPOINT).
struct WebKitTwitchAuth: TwitchAuthProviding {
    /// The persistent cookie store used by the chat webview and read here.
    @MainActor private var cookieStore: WKHTTPCookieStore {
        WKWebsiteDataStore.default().httpCookieStore
    }

    func token() async -> String? {
        let cookies = await allCookies()
        return cookies.first {
            $0.name == "auth-token" && $0.domain.contains("twitch.tv")
        }?.value
    }

    /// Remove all Twitch cookies, logging the user out.
    func logout() async {
        let cookies = await allCookies()
        let store = cookieStore
        for cookie in cookies where cookie.domain.contains("twitch.tv") {
            await withCheckedContinuation { cont in
                store.delete(cookie) { cont.resume() }
            }
        }
    }

    var canLogIn: Bool { true }
    func loginView() -> AnyView? { AnyView(TwitchLoginView()) }

    @MainActor private func allCookies() async -> [HTTPCookie] {
        let store = cookieStore
        return await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
    }
}

/// Safari's user agent as WebKit reports it, since it freezes the OS version
/// in it (iOS 26 reports e.g. `iPhone OS 18_7`).
struct WebKitUserAgent: UserAgentProviding {
    @MainActor func userAgent() async -> String {
        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = TwitchAPI.safariApplicationName
        let webView = WKWebView(frame: .zero, configuration: config)
        if let ua = try? await webView.evaluateJavaScript("navigator.userAgent") as? String { return ua }
        return await SafariUserAgent().userAgent()
    }
}

/// Twitch chat in a `WKWebView`, sharing the login's cookie store.
struct WebKitChat: ChatProviding {
    func chatView(url: URL, betterTTV: Bool) -> AnyView {
        AnyView(WebKitChatView(url: url, betterTTV: betterTTV))
    }
}

private struct WebKitChatView: View {
    let url: URL
    let betterTTV: Bool
    @AppStorage(ChatSettings.oledKey) private var oled = false

    var body: some View {
        WebView(url: url, betterTTV: betterTTV, fixedViewport: true, oledBlack: oled)
            .background(oled ? Color.black : Color.clear)
    }
}

extension Services {
    /// The full iOS app: WebKit chat, login and user agent.
    static let configured = Services(name: "webkit", auth: WebKitTwitchAuth(),
                                     userAgent: WebKitUserAgent(), chat: WebKitChat())
}

#if DEBUG
/// `/eval` runs in the chat webview.
extension WKWebView: DebugScriptTarget {
    var debugURL: String? { url?.absoluteString }

    func debugEvaluate(_ body: String, completion: @escaping (Result<Any?, Error>) -> Void) {
        callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
            completion(result.map { $0 as Any? }.mapError { error in
                let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                return message.map { DebugServer.ActionError($0) } ?? error
            })
        }
    }
}

/// Receives the console hook's messages.
final class DebugLogHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let line = String(format: "%.3f %@", Date().timeIntervalSince1970, "\(message.body)")
        print("[webview] \(line)")   // shows up in `devicectl ... launch --console`
        Task { @MainActor in DebugServer.shared.append(line) }
    }
}
#endif
