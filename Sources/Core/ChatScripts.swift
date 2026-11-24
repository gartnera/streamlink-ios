/// JavaScript shared by the chat web views (WebKit on iOS, UIWebView on tvOS).
enum ChatScripts {
    /// The BetterTTV userscript's loader: pull the hosted production build into
    /// Twitch pages (it keeps itself up to date, like the browser extension).
    static let betterTTVLoader = """
    (function () {
      if (!/(^|\\.)twitch\\.tv$/.test(location.hostname) || window.__bttvInjected) return;
      window.__bttvInjected = true;
      var script = document.createElement('script');
      script.src = 'https://cdn.betterttv.net/betterttv.js';
      (document.head || document.documentElement).appendChild(script);
    })();
    """
}
