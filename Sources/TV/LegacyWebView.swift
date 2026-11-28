import SwiftUI
import UIKit

/// tvOS has no public web view, but UIKit still carries the legacy, private
/// `UIWebView`. It's reached through the Objective-C runtime here: fine for a
/// sideloaded app, not for the App Store. It uses `HTTPCookieStorage.shared`
/// and the `UserAgent` registered default (see `TVServices`).
final class LegacyWebView: UIView {
    static var webViewClass: UIView.Type? { NSClassFromString("UIWebView") as? UIView.Type }

    private let web: UIView
    private(set) var currentURL: URL?
    /// Called after each page or frame finishes loading.
    var onFinishLoad: (() -> Void)?

    /// nil if this OS no longer ships UIWebView.
    static func make() -> LegacyWebView? {
        webViewClass.map { LegacyWebView(web: $0.init(frame: .zero)) }
    }

    private init(web: UIView) {
        self.web = web
        super.init(frame: .zero)
        backgroundColor = .clear
        web.isOpaque = false
        web.backgroundColor = .clear
        web.frame = bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(web)
        // The scroll view would inset the page by tvOS's safe area (80pt sides,
        // 60pt top/bottom), squeezing and shifting it inside the chat column.
        if let scrollView = web.value(forKey: "scrollView") as? UIScrollView {
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.backgroundColor = .clear
        }
        // UIWebView's delegate is unretained; cleared in deinit.
        web.setValue(self, forKey: "delegate")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    deinit { web.setValue(nil, forKey: "delegate") }

    func load(_ url: URL) {
        currentURL = url
        web.perform(NSSelectorFromString("loadRequest:"), with: URLRequest(url: url))
    }

    /// Run `js` synchronously and return its result as a string.
    @discardableResult
    func evaluate(_ js: String) -> String? {
        web.perform(NSSelectorFromString("stringByEvaluatingJavaScriptFromString:"), with: js)?
            .takeUnretainedValue() as? String
    }

    // UIWebViewDelegate, called via the runtime.
    @objc func webViewDidFinishLoad(_ webView: UIView) {
        onFinishLoad?()
    }
}

#if DEBUG
/// `/eval` runs in the chat. UIWebView's JS bridge is synchronous, so the body
/// runs as a plain (non-async) function; its return value comes back as JSON.
extension LegacyWebView: DebugScriptTarget {
    var debugURL: String? { currentURL?.absoluteString }

    func debugEvaluate(_ body: String, completion: @escaping (Result<Any?, Error>) -> Void) {
        let js = """
        (function () { try { return JSON.stringify({ v: (function () { \(body) \n})() }); }
          catch (e) { return JSON.stringify({ e: String(e) }); } })()
        """
        guard let out = evaluate(js), let data = out.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return completion(.failure(DebugServer.ActionError("evaluation failed")))
        }
        if let error = obj["e"] as? String { return completion(.failure(DebugServer.ActionError(error))) }
        completion(.success(obj["v"]))
    }
}
#endif

/// Twitch chat in a `LegacyWebView`. It's display-only: the remote can't
/// focus into a UIWebView, so the page just scrolls itself as messages arrive.
struct LegacyWebChat: ChatProviding {
    /// Page zoom for the chat (text size on a TV across the room).
    static let scaleKey = "tv_chat_scale"
    static let defaultScale = 1.5
    /// Pure black chat background, for OLED TVs.
    static let oledKey = "tv_chat_oled"
    /// Only the messages: no header, banners, input or buttons.
    static let minimalKey = "tv_chat_minimal"

    func chatView(url: URL, betterTTV: Bool) -> AnyView {
        // A new web view per page, never one navigated to a new page: UIWebView
        // can crash garbage-collecting the old page's document (a delegate call
        // from inside the collector, JSLock::DropAllLocks on the web thread).
        // Seen on an Apple TV when a handoff switched streams in place;
        // closing the player, which drops the whole view, never did it.
        AnyView(LegacyWebChatView(url: url, betterTTV: betterTTV).id(url))
    }
}

private struct LegacyWebChatView: UIViewRepresentable {
    let url: URL
    let betterTTV: Bool
    @Environment(\.chatRemote) private var remote
    // Observed so a settings change re-runs updateUIView.
    @AppStorage(LegacyWebChat.scaleKey) private var scale = LegacyWebChat.defaultScale
    @AppStorage(LegacyWebChat.oledKey) private var oled = true
    @AppStorage(LegacyWebChat.minimalKey) private var minimal = false
    @Environment(\.chatInteracting) private var interacting

    /// The current settings, read by page loads (which outlive one update).
    final class Coordinator {
        var style = PageStyle(scale: LegacyWebChat.defaultScale, oled: true, minimal: false)
        var betterTTV = true
        /// What the current page has; nil after a load.
        var applied: PageStyle?
    }

    struct PageStyle: Equatable {
        var scale: Double
        var oled: Bool
        var minimal: Bool
    }

    /// Minimal chat is lifted while the remote is driving the page.
    private var style: PageStyle {
        PageStyle(scale: scale, oled: oled, minimal: minimal && !interacting)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        guard let web = LegacyWebView.make() else { return UIView() }
        remote?.web = web
        let coordinator = context.coordinator
        coordinator.style = style
        coordinator.betterTTV = betterTTV
        web.onFinishLoad = { [weak web, coordinator] in
            guard let web else { return }
            Self.applyPageStyle(web, coordinator.style)
            coordinator.applied = coordinator.style
            if coordinator.betterTTV { web.evaluate(ChatScripts.betterTTVLoader) }
        }
        #if DEBUG
        if DebugServer.enabled { DebugServer.shared.attach(web) }
        #endif
        web.load(url)
        return web
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard let web = view as? LegacyWebView else { return }
        let coordinator = context.coordinator
        coordinator.style = style
        coordinator.betterTTV = betterTTV   // applies from the next page load
        if web.currentURL != url {
            coordinator.applied = nil
            web.load(url)
        } else if let applied = coordinator.applied, applied != coordinator.style {
            // Only on a change (settings, chat focus): this runs on every player update.
            Self.applyPageStyle(web, coordinator.style, over: applied)
            coordinator.applied = coordinator.style
            // The navigator may have looked before the buttons were un-hidden.
            // After this view update: refresh publishes the hint's label.
            if !coordinator.style.minimal { DispatchQueue.main.async { [remote] in remote?.refresh() } }
        }
    }

    /// CSS zoom on the root, so the page lays out at column width / scale,
    /// and (per the setting) pure black backgrounds for OLED TVs.
    /// Zoom and OLED every time (cheap, and restores what a Twitch re-render
    /// dropped); minimal only when it changed (nil `old`: a fresh page).
    private static func applyPageStyle(_ web: LegacyWebView, _ style: PageStyle, over old: PageStyle? = nil) {
        web.evaluate("document.documentElement.style.zoom = '\(style.scale)'")
        web.evaluate(style.oled ? ChatScripts.oledBlack : ChatScripts.oledBlackRemove)
        if style.minimal != old?.minimal {
            web.evaluate("(window.__tvmin || (\(minimalJS)))(\(style.minimal))")
        }
    }

    /// Minimal chat: only the message list. Walks up from it (role=log) and
    /// hides every sibling on the way: header, gift leaderboard, highlight
    /// banners, input, snackbars. Re-applied as Twitch adds elements.
    private static let minimalJS = """
    window.__tvmin = (function () {
      var on = false, pending = false;
      // Inline !important: Twitch's own display rules are !important too.
      function apply() {
        pending = false;
        var marked = document.querySelectorAll('[data-tvmin]');
        for (var i = 0; i < marked.length; i++) {
          marked[i].removeAttribute('data-tvmin');
          marked[i].style.removeProperty('display');
        }
        if (!on) return;
        for (var e = document.querySelector('[role="log"]'); e && e.parentElement && e !== document.body; e = e.parentElement) {
          var kids = e.parentElement.children;
          for (var j = 0; j < kids.length; j++) {
            var k = kids[j];
            if (k === e || /^(SCRIPT|STYLE|LINK)$/.test(k.tagName)) continue;
            k.setAttribute('data-tvmin', '');
            k.style.setProperty('display', 'none', 'important');
          }
        }
      }
      new MutationObserver(function (records) {
        if (!on || pending) return;
        // Skip our own attribute changes; batch the rest.
        pending = true;
        setTimeout(apply, 250);
      }).observe(document.body, { childList: true, subtree: true });
      // Back to the newest messages when turned on: the reflow can leave the
      // log scrolled up (paused), with the "Chat paused" footer now hidden.
      function toBottom() {
        for (var e = document.querySelector('[role="log"]'); e && e !== document.body; e = e.parentElement) {
          if (e.scrollHeight > e.clientHeight + 1) e.scrollTop = e.scrollHeight;
        }
      }
      return function (enable) {
        var was = on;
        on = enable;
        apply();
        if (on && !was) setTimeout(toBottom, 50);
      };
    })()
    """
}
