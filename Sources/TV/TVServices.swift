import Foundation

extension Services {
    /// tvOS: no login (nothing to type a password into), Safari's user agent,
    /// and chat in the private UIWebView when the OS still ships it.
    static var configured: Services {
        // UIWebView reads its user agent from this default; present as iPhone
        // Safari, like our API requests, so Twitch serves its mobile chat.
        UserDefaults.standard.register(defaults: ["UserAgent": SafariUserAgent.string])
        return Services(name: "tv", auth: AnonymousTwitchAuth(), userAgent: SafariUserAgent(),
                        chat: LegacyWebView.webViewClass != nil ? LegacyWebChat() : nil)
    }
}
