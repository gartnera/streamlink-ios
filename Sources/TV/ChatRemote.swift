import SwiftUI

/// Drives the chat web page with the Siri Remote. A UIWebView can't take
/// focus or touches on tvOS, so a script tracks a "current" button on the
/// page and marks it with a bold outline, arrows move it to the nearest
/// visible button in that direction, and Select clicks it. Enough to dismiss Twitch's chat rules,
/// "chat paused" and similar prompts.
@MainActor
final class ChatRemote: ObservableObject {
    enum Direction: String { case up, down, left, right }

    /// The chat page, registered by the chat view while it's on screen.
    weak var web: LegacyWebView?
    /// Whether the user is currently driving the chat (focus is in it).
    @Published private(set) var active = false
    /// Label of the current button, for the on-screen hint.
    @Published private(set) var current = ""
    /// Picks another button when the current one goes away.
    private var timer: Timer?
    /// Bumped to ask the player screen to move focus into (or out of) chat.
    @Published private(set) var focusRequest = 0
    @Published private(set) var exitRequest = 0

    func requestFocus() { focusRequest += 1 }
    func requestExit() { exitRequest += 1 }

    func begin() {
        active = true
        run("start()")
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.run("refresh()") }
        }
    }

    func move(_ direction: Direction) {
        run("move('\(direction.rawValue)')")
    }

    func select() {
        debugTrace("chat select")
        run("select()")
    }

    func end() {
        active = false
        timer?.invalidate()
        timer = nil
        run("stop()")
    }

    /// Run a navigator call; each returns the current button's label.
    private func run(_ call: String) {
        let label = web?.evaluate("(window.__tvnav || (\(Self.navigatorJS))).\(call)") ?? ""
        if current != label { current = label }
    }

    /// Defines `window.__tvnav`; each method returns the current button's label.
    private static let navigatorJS = """
    window.__tvnav = (function () {
      var cur = null;
      // Bold enough to spot from the couch on any of Twitch's backgrounds.
      var style = document.createElement('style');
      style.textContent = '.__tvnav-focus { outline: 4px solid #fff !important; ' +
        'outline-offset: 2px !important; border-radius: 6px !important; ' +
        'box-shadow: 0 0 0 8px rgba(0, 0, 0, 0.8), 0 0 18px 8px rgba(255, 255, 255, 0.9) !important; ' +
        'position: relative; z-index: 1000; }';
      (document.head || document.documentElement).appendChild(style);
      var selector = 'button, a[href], [role="button"], [role="checkbox"], [role="menuitem"], ' +
        'input[type="checkbox"], input[type="radio"], summary';
      function zoom() { return parseFloat(document.documentElement.style.zoom) || 1; }
      function visible(el) {
        var r = el.getBoundingClientRect(), z = zoom();
        // innerWidth/innerHeight are in zoomed px; rects in CSS px.
        if (r.width < 2 || r.height < 2 || r.bottom <= 0 || r.right <= 0 ||
            r.top >= innerHeight / z || r.left >= innerWidth / z) return false;
        var s = getComputedStyle(el);
        if (s.visibility === 'hidden' || s.display === 'none' || el.disabled) return false;
        // Only what's on top at its center (not covered by a modal). Under CSS
        // zoom, elementFromPoint takes CSS px in the Simulator's engine but
        // zoomed px on a real Apple TV, so accept either.
        var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
        function on(hit) { return !!hit && (el === hit || el.contains(hit) || hit.contains(el)); }
        return on(document.elementFromPoint(cx, cy)) || on(document.elementFromPoint(cx * z, cy * z));
      }
      // Not the message list (role=log): every username there is a button.
      function candidates() {
        return Array.prototype.filter.call(document.querySelectorAll(selector), function (el) {
          return !el.closest('[role="log"]') && visible(el);
        });
      }
      function center(el) {
        var r = el.getBoundingClientRect();
        return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
      }
      function label(el) {
        if (!el) return '';
        var t = el.getAttribute('aria-label') || el.getAttribute('title') || el.textContent || el.tagName;
        return t.replace(/\\s+/g, ' ').trim().slice(0, 60);
      }
      function info() { return label(cur); }
      function set(el) {
        if (cur) cur.classList.remove('__tvnav-focus');
        cur = el;
        if (el) { el.classList.add('__tvnav-focus'); el.scrollIntoView({ block: 'nearest' }); }
        return info();
      }
      // The button went away (a dismissed prompt): pick another.
      function refresh() {
        return cur && cur.isConnected && visible(cur) ? info() : start();
      }
      function start() {
        var c = candidates();
        if (cur && c.indexOf(cur) >= 0) return set(cur);
        // Start at the top (where the consent prompt sits), leftmost first.
        c.sort(function (a, b) { return center(a).y - center(b).y || center(a).x - center(b).x; });
        return set(c[0] || null);
      }
      function move(dir) {
        var c = candidates();
        if (!cur || c.indexOf(cur) < 0) return start();
        var o = center(cur), best = null, bestScore = Infinity;
        c.forEach(function (el) {
          if (el === cur) return;
          var p = center(el), dx = p.x - o.x, dy = p.y - o.y;
          var along = { up: -dy, down: dy, left: -dx, right: dx }[dir];
          var across = (dir === 'up' || dir === 'down') ? Math.abs(dx) : Math.abs(dy);
          if (along <= 4) return;
          var score = along + across * 2;
          if (score < bestScore) { bestScore = score; best = el; }
        });
        return set(best || cur);
      }
      function select() {
        if (!cur) return start();
        var el = cur;
        el.click();
        // The click may remove the button (a dismissed prompt); move on.
        return el.isConnected && visible(el) ? set(el) : start();
      }
      function stop() { return set(null); }
      return { start: start, move: move, select: select, refresh: refresh, stop: stop };
    })()
    """
}

private struct ChatRemoteKey: EnvironmentKey {
    static let defaultValue: ChatRemote? = nil
}

extension EnvironmentValues {
    /// The remote driver the chat view registers its page with.
    var chatRemote: ChatRemote? {
        get { self[ChatRemoteKey.self] }
        set { self[ChatRemoteKey.self] = newValue }
    }
}
