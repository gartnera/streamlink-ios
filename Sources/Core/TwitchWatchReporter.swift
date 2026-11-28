import Foundation
import AVFoundation

/// Opt-in "minute-watched" reporting, so Twitch counts the logged-in user as
/// watching while a live channel plays here. Twitch's own player sends these
/// events; without them, things that depend on watching (channel points,
/// drops, likely gift-sub eligibility) don't credit viewers of this app.
///
/// Undocumented and best-effort, so it fails closed: nothing is sent unless
/// the setting is on, the user is logged in, a Twitch live channel is actually
/// playing, and the user, channel and broadcast IDs and the event URL were all
/// read successfully. Network errors and "offline" (Twitch's API lags a new
/// stream) are retried on the next tick, at most `maxFailures` in a row; an
/// unexpected response, a bad ID or a login change stops it for that channel
/// until another channel loads, the login changes or the setting is toggled.
///
/// Load on Twitch: at most one event a minute app-wide; setup (user, channel
/// and broadcast IDs, event URL) only after the first minute played; the user
/// ID cached per login, the event URL for an hour, and the broadcast ID
/// re-read every 10 minutes and on reconnects.
@MainActor
final class TwitchWatchReporter {
    static let settingKey = "twitch_watch_events"

    /// What it's doing, for the debug server and smoke test.
    private(set) var status = "off"
    /// Events Twitch accepted (204) for the current stream.
    private(set) var sentCount = 0
    private(set) var channel: String?

    private var task: Task<Void, Never>?
    /// Bumped by each start/stop; a session that sees a newer one ends.
    private var generation = 0
    /// Set by a reconnect: re-read the broadcast ID (a restarted stream has a new one).
    private var refreshRequested = false

    static var enabled: Bool { UserDefaults.standard.bool(forKey: settingKey) }

    /// Seconds between events: a minute, as the web player; shorter in DEBUG
    /// with `--watch-interval <s>` for testing.
    private static var interval: TimeInterval {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--watch-interval"), i + 1 < args.count,
           let s = TimeInterval(args[i + 1]), s >= 5 { return s }
        #endif
        return 60
    }

    /// The broadcast ID is re-read this often, to notice a stream ending or restarting.
    private static let refreshInterval: TimeInterval = 600
    /// While paused or buffering, how often to look again (no requests).
    private static let pausedPoll: TimeInterval = 5
    /// Transient failures in a row before giving up on the channel.
    private static let maxFailures = 5

    /// The channel login of a live-channel URL on twitch.tv (scheme optional;
    /// not clips, VODs or other Twitch pages).
    static func liveChannel(from url: String) -> String? {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        guard let host = URL(string: s)?.host?.lowercased(),
              ["twitch.tv", "www.twitch.tv", "m.twitch.tv"].contains(host) else { return nil }
        return TwitchMetadata.channel(from: s)
    }

    /// Start reporting for the just-loaded `url` (replacing any earlier
    /// session), if it's a Twitch live channel and the setting is on.
    /// `isPlaying` is checked before every event.
    func start(url: String, isPlaying: @escaping @MainActor () -> Bool) {
        let login = Self.liveChannel(from: url)
        if let login, login == channel, Self.enabled {
            // A quality switch or reconnect keeps the session, re-reading the
            // broadcast ID; one stopped for good stays stopped (no retry loop
            // through reconnects).
            if task != nil { refreshRequested = true; return }
            if status.hasPrefix("stopped") { return }
        }
        stop()
        guard Self.enabled else { status = "off"; return }
        guard let login else { status = "inactive: not a Twitch live channel"; return }
        channel = login
        let gen = generation
        status = "waiting for the first minute"
        task = Task { [weak self] in
            await self?.run(login: login, generation: gen, isPlaying: isPlaying)
        }
    }

    /// The setting changed: stop at once when turned off; start for what's
    /// playing when turned on.
    func settingChanged(playingURL: String?, isPlaying: @escaping @MainActor () -> Bool) {
        guard Self.enabled else { return stop() }
        guard task == nil, let playingURL else { return }
        stop()   // clears a stopped state: toggling is the way to retry
        start(url: playingURL, isPlaying: isPlaying)
    }

    /// A login or logout finished: start over for what's playing (a session
    /// stopped by the logout resumes after logging back in).
    func loginChanged(playingURL: String?, isPlaying: @escaping @MainActor () -> Bool) {
        stop()
        if let playingURL { start(url: playingURL, isPlaying: isPlaying) }
    }

    func stop() {
        generation += 1
        task?.cancel()
        task = nil
        channel = nil
        sentCount = 0
        refreshRequested = false
        status = Self.enabled ? "idle" : "off"
    }

    /// Ends the session with `reason`; nothing more is sent until the next start.
    private func fail(_ reason: String, generation gen: Int) {
        guard gen == generation else { return }
        status = "stopped: \(reason)"
        NSLog("[Streamlink] watch events stopped: \(reason)")
        task = nil
    }

    private struct Session {
        let token: String, user: String, channel: String, spade: URL
        var broadcast: String
        var refreshed: Date
    }

    private func run(login: String, generation gen: Int, isPlaying: @escaping @MainActor () -> Bool) async {
        let current = { [weak self] in self?.generation == gen && !Task.isCancelled }
        // Read on the first tick, not at start: channel hopping or a quick
        // close costs Twitch no requests at all.
        var session: Session?
        var failures = 0
        var wait = Self.interval

        while current() {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard current() else { return }
            // Settings can change mid-stream; the setting going off ends it.
            guard Self.enabled else { return fail("setting turned off", generation: gen) }
            // Only minutes actually played count: look again soon while
            // paused or buffering.
            guard isPlaying() else { status = "waiting: not playing"; wait = Self.pausedPoll; continue }
            // App-wide floor: never two events closer than the interval, even
            // across sessions (a new channel waits out the previous event).
            if let last = Self.lastSent {
                let left = Self.interval - Date().timeIntervalSince(last)
                if left > 0 { wait = left; continue }
            }
            wait = Self.interval
            do {
                try await tick(login: login, session: &session, current: current)
                guard current() else { return }
                failures = 0
                sentCount += 1
                status = "watching"
                NSLog("[Streamlink] watch event \(sentCount) sent for \(login)")
            } catch let f as Failure where f.transient && failures + 1 < Self.maxFailures {
                guard current() else { return }
                failures += 1
                status = "retrying (\(failures)/\(Self.maxFailures)): \(f.message)"
                NSLog("[Streamlink] watch event failed, will retry: \(f.message)")
            } catch {
                return fail(error.localizedDescription, generation: gen)
            }
        }
    }

    /// One event: set up or refresh the session as needed, then send. Throws
    /// before sending if anything isn't as expected.
    private func tick(login: String, session: inout Session?, current: () -> Bool) async throws {
        guard let token = await Services.current.auth.token() else {
            throw Failure(message: "not logged in")
        }
        if var s = session {
            // A logout or account switch since the start ends it.
            guard s.token == token else { throw Failure(message: "login changed") }
            if refreshRequested || Date().timeIntervalSince(s.refreshed) >= Self.refreshInterval {
                refreshRequested = false
                guard let st = try await Self.stream(login: login) else {
                    throw Failure(message: "channel is offline", transient: true)
                }
                guard st.channel == s.channel else { throw Failure(message: "channel ID changed") }
                s.broadcast = st.broadcast
                s.refreshed = Date()
                session = s
            }
        } else {
            async let user = Self.userID(token: token)
            async let stream = Self.stream(login: login)
            async let url = Self.spadeURL()
            let (u, st, sp) = try await (user, stream, url)
            guard let st else { throw Failure(message: "channel is offline", transient: true) }
            session = Session(token: token, user: u, channel: st.channel, spade: sp,
                              broadcast: st.broadcast, refreshed: Date())
            refreshRequested = false
        }
        guard current(), let s = session else { throw CancellationError() }
        let event: [[String: Any]] = [[
            "event": "minute-watched",
            "properties": [
                "channel_id": s.channel, "broadcast_id": s.broadcast, "player": "site",
                "user_id": s.user, "live": true, "channel": login,
            ] as [String: Any],
        ]]
        // Counted before the request, so a slow or failed one still holds the floor.
        Self.lastSent = Date()
        try await Self.send(event, to: s.spade)
    }

    /// When the last event was sent, by any session.
    private static var lastSent: Date?

    // MARK: - Twitch

    private struct Failure: LocalizedError {
        let message: String
        /// Worth trying again next tick (network errors, "offline").
        var transient = false
        var errorDescription: String? { message }
    }

    /// Numeric Twitch IDs are all digits; anything else is a sign the response
    /// isn't what we expect.
    private static func isID(_ s: String?) -> Bool {
        guard let s, !s.isEmpty else { return false }
        return s.allSatisfy(\.isASCII) && s.allSatisfy(\.isNumber)
    }

    /// The logged-in user's ID, from their own token.
    private static var cachedUserID: (token: String, id: String)?

    private static func userID(token: String) async throws -> String {
        if let c = cachedUserID, c.token == token { return c.id }
        let data = try await TwitchAPI.gql(["query": "query { currentUser { id } }"], authToken: token)
        let id = (data["currentUser"] as? [String: Any])?["id"] as? String
        guard let id, isID(id) else { throw Failure(message: "couldn't read user ID") }
        cachedUserID = (token, id)
        return id
    }

    /// The channel's ID and live broadcast ID, or nil if it's offline.
    private static func stream(login: String) async throws -> (channel: String, broadcast: String)? {
        let data = try await TwitchAPI.gql([
            "query": "query($login: String!) { user(login: $login) { id stream { id } } }",
            "variables": ["login": login],
        ])
        guard let user = data["user"] as? [String: Any], let channel = user["id"] as? String, isID(channel) else {
            throw Failure(message: "couldn't read channel ID")
        }
        guard let stream = user["stream"] as? [String: Any] else { return nil }
        guard let broadcast = stream["id"] as? String, isID(broadcast) else {
            throw Failure(message: "couldn't read broadcast ID")
        }
        return (channel, broadcast)
    }

    private static var cachedSpadeURL: (url: URL, at: Date)?

    /// The event URL from the web app's settings script (linked from any
    /// twitch.tv page), cached for an hour. Only https on a twitch.tv host is
    /// accepted.
    private static func spadeURL() async throws -> URL {
        if let c = cachedSpadeURL, Date().timeIntervalSince(c.at) < 3600 { return c.url }
        // A desktop user agent: a mobile one is redirected to m.twitch.tv,
        // which doesn't link the settings script.
        let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 " +
            "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        func get(_ url: URL) async throws -> String {
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await fetch(req)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8) else {
                throw Failure(message: "couldn't load \(url.host ?? "page")")
            }
            return text
        }
        let page = try await get(URL(string: "https://www.twitch.tv/")!)
        guard let settings = firstMatch(#"https://(?:static\.twitchcdn\.net|assets\.twitch\.tv)/config/settings\.[0-9a-f]+\.js"#, in: page)
            .flatMap(URL.init(string:)) else { throw Failure(message: "couldn't find Twitch settings script") }
        let script = try await get(settings)
        guard let raw = firstMatch(#""spade_url":"([^"]+)""#, in: script, group: 1),
              let url = URL(string: raw.replacingOccurrences(of: "\\/", with: "/")),
              url.scheme == "https", let host = url.host?.lowercased(),
              host == "twitch.tv" || host.hasSuffix(".twitch.tv") else {
            throw Failure(message: "no valid event URL in Twitch settings")
        }
        cachedSpadeURL = (url, Date())
        return url
    }

    private static func firstMatch(_ pattern: String, in text: String, group: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: group), in: text) else { return nil }
        return String(text[r])
    }

    /// A request whose network error names the host: a DNS blocker (spade.twitch.tv
    /// is on tracker blocklists) otherwise surfaces as a bare "bad URL".
    private static func fetch(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: req)
        } catch let error as URLError {
            let host = req.url?.host ?? "Twitch"
            throw Failure(message: "couldn't reach \(host) (URL error \(error.code.rawValue); blocked by a DNS filter?)",
                          transient: true)
        }
    }

    /// POST events as the web player does: base64 JSON in a `data` form field.
    /// Twitch answers 204; anything else is treated as a failure.
    private static func send(_ events: [[String: Any]], to url: URL) async throws {
        let json = try JSONSerialization.data(withJSONObject: events)
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = json.base64EncodedString().addingPercentEncoding(withAllowedCharacters: allowed)!
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        await TwitchAPI.browserHeaders().forEach { req.setValue($1, forHTTPHeaderField: $0) }
        req.setValue("https://www.twitch.tv", forHTTPHeaderField: "Origin")
        req.setValue("https://www.twitch.tv/", forHTTPHeaderField: "Referer")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("data=\(encoded)".utf8)
        let (_, response) = try await fetch(req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 204 else { throw Failure(message: "Twitch answered HTTP \(code)") }
    }

    /// For the debug server and smoke test.
    var debugState: [String: Any] {
        ["enabled": Self.enabled, "status": status, "sent": sentCount, "channel": channel as Any,
         "interval": Self.interval]
    }
}
