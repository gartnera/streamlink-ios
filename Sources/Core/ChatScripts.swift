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

    /// Pure black chat backgrounds, for OLED screens. Twitch's dark theme
    /// paints near-black greys through these variables; only the dark theme
    /// is touched, since the light theme's dark text would vanish. Popups
    /// (`--color-background-float`) stay grey so they stand out.
    static let oledBlack = """
    (function () {
      if (document.getElementById('__oled')) return;
      var style = document.createElement('style');
      style.id = '__oled';
      // On every element: theme sections (e.g. the chat's dark-theme section)
      // redefine these variables, which would shadow an override on the root.
      var dark = '.tw-root--theme-dark';
      style.textContent = dark + ', ' + dark + ' * { --color-background-body: #000 !important; ' +
        '--color-background-base: #000 !important; --color-background-alt: #000 !important; ' +
        '--color-background-alt-2: #000 !important; } ' +
        // .chat-room's dark grey is hard-coded, not from a variable.
        dark + ', ' + dark + ' body, ' + dark + ' .chat-room { background: #000 !important; }';
      (document.head || document.documentElement).appendChild(style);
    })()
    """

    /// Undoes `oledBlack`.
    static let oledBlackRemove = "(function () { var s = document.getElementById('__oled'); if (s) s.remove(); })()"
}
