import Combine
import Foundation
import Network
import UIKit
import os

private let log = Logger(subsystem: "com.agartner.streamlink", category: "Handoff")

/// Hands the playing stream between the iOS and tvOS apps on the same network,
/// and lets a phone drive a TV. Apple's Handoff (NSUserActivity) doesn't reach
/// tvOS, so this is our own small Bonjour link, shared by both apps:
///
///   • Every running app advertises `_slhandoff._tcp`, with its install id and
///     the stream it's playing in the TXT record, and browses for the others.
///   • Pairing: the first command to a device asks it to show a 4-digit code,
///     which is typed in on the sender. Both then keep a shared random token,
///     and `play`/`stop` without it are refused. Either side can forget it.
///   • Push (`send(to:)`): the peer opens our stream; ours stops, and we become
///     its remote (`remote`): the phone shows chat for what the TV plays, and
///     streams opened on the phone go to the TV, until it's taken back.
///   • Pull (`take(from:)`): a peer's stream opens here, then the peer stops.
///   • Automatic (`autoKey`, on both devices): a TV with its app in the
///     foreground advertises `a=1`; a paired phone then plays there instead:
///     its current stream is pushed, and streams it opens go to the TV. Taking
///     the stream back, stopping or disconnecting turns that off for the TV
///     until its app next comes to the foreground.
///
/// Requests are one line of JSON over TCP, answered with one line. Every
/// request carries `from` (install id) and `name`; commands carry `token`:
///
///     {"op":"pair_begin"}                      → {"ok":true}       (shows a code)
///     {"op":"pair","code":"1234"}              → {"ok":true,"token":"…"}
///     {"op":"play","url":"…","token":"…"}      → {"ok":true}       (once it plays)
///     {"op":"stop","url":"…","token":"…"}      → {"ok":true}       (if that's playing)
///     {"op":"state"}                           → {"ok":true,"advertised":{…}}
///     a bad token                              → {"ok":false,"unpaired":true}
///
/// Only the page URL travels: each side opens it at its own quick quality (a
/// phone on cellular may cap at 720p; the TV wants best). The link is plain TCP
/// on the local network, so the token keeps out other devices' apps, not
/// someone sniffing the Wi-Fi during pairing.
@MainActor
final class Handoff: ObservableObject {
    static let shared = Handoff()
    static let serviceType = "_slhandoff._tcp"

    struct Peer: Identifiable, Hashable {
        /// The peer's install id (stable across launches; pairings are keyed by it).
        let id: String
        /// The Bonjour service name: the device's name, made unique by Bonjour.
        let name: String
        /// "iOS", "tvOS" or "mac".
        let platform: String
        /// The stream page it's playing (e.g. https://twitch.tv/x), nil if idle.
        let url: String?
        let title: String?
        /// Takes streams automatically: a TV in the foreground with the setting on.
        let auto: Bool
        /// Playing something, even when its URL is too long to advertise (`url` nil).
        let playing: Bool
        let endpoint: NWEndpoint

        var isTV: Bool { platform == "tvOS" }
        var symbol: String { isTV ? "appletv" : platform == "mac" ? "macbook" : "iphone" }
    }

    /// A device we're the remote for: it plays, we show its chat.
    struct Remote: Equatable {
        var peer: Peer
        /// What it's playing (as last sent by us or advertised by it).
        var url: String
        /// Whether its advertisement has shown `url` yet; until then a stale
        /// (or empty) advertisement is ignored.
        var confirmed: Bool
    }

    /// A 4-digit code we show while another device pairs with us.
    struct ShownCode: Equatable {
        let code: String
        let from: String
        let name: String
        let expires: Date
        var attempts = 0
    }

    struct Pairing: Codable, Equatable {
        var name: String
        var token: String
    }

    /// Other apps found on the network, TVs first.
    @Published private(set) var peers: [Peer] = []
    @Published private(set) var remote: Remote?
    /// The peer a command is in progress with, for a spinner.
    @Published private(set) var busyPeer: String?
    /// Paired devices by install id.
    @Published private(set) var paired: [String: Pairing] = [:]
    /// Set while another device is pairing with us: show this code.
    @Published private(set) var shownCode: ShownCode?
    /// Set while we're pairing with a peer: ask for the code it shows.
    @Published private(set) var codeRequestPeer: String?
    /// Our TXT record as last advertised.
    @Published private(set) var advertised: [String: String] = [:]
    @Published private(set) var listening = false

    /// Setting, on both devices: hand streams to a paired TV whose app is open.
    static let autoKey = "handoff_auto"
    /// Off in smoke runs, which measure playback here.
    private var autoEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.autoKey) && !ProcessInfo.processInfo.arguments.contains("--smoke-url")
    }
    /// TVs not to hand to automatically (taken back from), until they stop
    /// advertising `a=1` (their app left the foreground).
    private var autoSuppressed: Set<String> = []
    /// When each suppressed TV dropped out of the browse results.
    private var suppressedMissingSince: [String: Date] = [:]

    /// Our name as other devices see it: the one Bonjour registered (see
    /// `makeService`), else `UIDevice`'s, which since iOS/tvOS 16 is only the
    /// model ("Apple TV") without an entitlement Apple has to grant.
    private var deviceName: String { registeredName ?? UIDevice.current.name }
    private var registeredName: String?
    /// This install's id: tells our own advertisement apart, and keys pairings.
    let instanceID: String = {
        let key = "handoff_id"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()
    private static let pairedKey = "handoff_paired_v1"
    private static let platform: String = {
        switch UIDevice.current.userInterfaceIdiom {
        case .tv: return "tvOS"
        case .mac: return "mac"
        default: return ProcessInfo.processInfo.isiOSAppOnMac ? "mac" : "iOS"
        }
    }()

    private weak var controller: StreamController?
    /// Opens a URL here the way the UI does; returns whether it's now playing.
    private var openHere: ((String) async -> Bool)?
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var cancellables = Set<AnyCancellable>()
    private var codeContinuation: CheckedContinuation<String?, Never>?
    private var pairingInProgress = false
    private nonisolated static let queue = DispatchQueue(label: "com.agartner.streamlink.handoff")

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.pairedKey),
           let stored = try? JSONDecoder().decode([String: Pairing].self, from: data) {
            paired = stored
        }
    }

    /// Start advertising and browsing (once). `open` plays a URL here the way
    /// the UI does (for pushes, and `take`), returning whether it plays.
    func start(controller: StreamController, open: @escaping (String) async -> Bool) {
        guard self.controller == nil else { return }
        self.controller = controller
        openHere = open
        advertised = currentTXT()
        // Re-advertise as the stream changes (the controller re-publishes the
        // player's changes too, so debounce).
        controller.objectWillChange
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshAdvertisement()
                self?.autoHandoffIfNeeded()
            }
            .store(in: &cancellables)
        let nc = NotificationCenter.default
        // A suspended app's sockets can be reclaimed; check on the way back.
        nc.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.restartIfNeeded() }
            .store(in: &cancellables)
        // `a=1` only while in the foreground (and the setting changes).
        Publishers.Merge3(nc.publisher(for: UIApplication.didBecomeActiveNotification),
                          nc.publisher(for: UIApplication.willResignActiveNotification),
                          nc.publisher(for: UserDefaults.didChangeNotification))
            .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshAdvertisement()
                self?.autoHandoffIfNeeded()
            }
            .store(in: &cancellables)
        startListener()
        startBrowser()
    }

    func isPaired(_ peer: Peer) -> Bool { paired[peer.id] != nil }

    /// Pair with `peer` ahead of time (from Settings); it shows a code to type here.
    @discardableResult
    func pair(with peer: Peer) async -> Bool {
        busyPeer = peer.name
        defer { busyPeer = nil }
        return await ensurePaired(peer)
    }

    // MARK: - Automatic

    /// The TV to play on automatically, if any: paired, its app open with the
    /// setting on, the setting on here too, and not just taken back from.
    var autoTarget: Peer? {
        guard autoEnabled, !Self.isTVApp else { return nil }
        return peers.first { $0.isTV && $0.auto && isPaired($0) && !autoSuppressed.contains($0.id) }
    }

    private static var isTVApp: Bool { platform == "tvOS" }

    /// Push what's playing here to the auto target, if there is one.
    private func autoHandoffIfNeeded() {
        guard remote == nil, busyPeer == nil, let target = autoTarget,
              let controller, controller.player.hasStream, controller.playingURL != nil,
              !controller.busy else { return }
        log.notice("auto handoff to \(target.name, privacy: .public)")
        // Busy now, not once the Task runs: another trigger in this turn of the
        // run loop would otherwise send it twice.
        busyPeer = target.name
        let generation = controller.loadGeneration
        Task {
            guard let controller = self.controller, let url = controller.playingURL else {
                busyPeer = nil
                return
            }
            if await play(url, on: target, interactive: false) {
                if controller.loadGeneration == generation, controller.player.hasStream { controller.stop() }
            } else {
                autoSuppressed.insert(target.id)   // don't retry in a loop
            }
        }
    }

    /// Open `url` on the auto target instead of here; false if there's none
    /// (or it failed, and the caller should play here).
    func openOnAutoTarget(_ url: String) async -> Bool {
        guard remote == nil, busyPeer == nil, let target = autoTarget else { return false }
        if await play(url, on: target, interactive: false) { return true }
        autoSuppressed.insert(target.id)
        return false
    }

    func forget(_ id: String) {
        paired.removeValue(forKey: id)
        persistPaired()
    }

    // MARK: - Commands

    /// Play our stream on `peer`, stop ours, and become its remote.
    func send(to peer: Peer) async {
        guard let controller, controller.player.hasStream, let url = controller.playingURL else {
            controller?.status = "Error: nothing playing to hand off"
            return
        }
        let generation = controller.loadGeneration
        guard await play(url, on: peer, interactive: true) else { return }
        // Not a stream (re)started here while the peer was opening this one.
        if controller.loadGeneration == generation, controller.player.hasStream { controller.stop() }
    }

    /// Open `url` on the device we're the remote for.
    func playOnRemote(_ url: String) async {
        guard let remote else { return }
        _ = await play(url, on: currentPeer(remote.peer), interactive: true)
    }

    /// `interactive`: may ask for a pairing code (not for automatic handoff).
    private func play(_ url: String, on peer: Peer, interactive: Bool) async -> Bool {
        busyPeer = peer.name
        defer { busyPeer = nil }
        controller?.status = "Opening on \(peer.name)…"
        // Generous: the peer resolves the stream before it answers.
        switch await command(peer, "play", ["url": url], timeout: 30, interactive: interactive) {
        case .ok:
            log.notice("playing \(url, privacy: .public) on \(peer.name, privacy: .public)")
            remote = Remote(peer: peer, url: url, confirmed: peer.url == url)
            controller?.status = "Playing on \(peer.name)"
            return true
        case .failed(let message) where message == Self.timedOut:
            // It may still be resolving: playing there late is still playing there
            // (and this side mustn't play it too).
            if await peerStartsPlaying(peer, url) {
                remote = Remote(peer: currentPeer(peer), url: url, confirmed: true)
                controller?.status = "Playing on \(peer.name)"
                return true
            }
            controller?.status = "Error: couldn't play on \(peer.name): \(message)"
            return false
        case .failed(let message):
            controller?.status = "Error: couldn't play on \(peer.name): \(message)"
            return false
        case .cancelled:
            // Clear our progress message, not an error saying why it was cancelled.
            if controller?.status.hasPrefix("Opening on") == true { controller?.status = "" }
            return false
        }
    }

    /// Whether `peer` advertises `url` within the next 30 s (after a timed-out play).
    private func peerStartsPlaying(_ peer: Peer, _ url: String) async -> Bool {
        for _ in 0..<15 {
            if currentPeer(peer).url == url { return true }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return currentPeer(peer).url == url
    }

    /// Become `peer`'s remote for what it's playing, without moving the stream.
    /// Only when nothing plays here (the remote view replaces the local player).
    func attach(to peer: Peer) async {
        guard let url = peer.url, controller?.player.hasStream != true else { return }
        busyPeer = peer.name
        defer { busyPeer = nil }
        guard await ensurePaired(peer) else { return }
        remote = Remote(peer: peer, url: url, confirmed: true)
    }

    /// Play `peer`'s stream here, then ask it to stop.
    func take(from peer: Peer) async {
        guard let url = peer.url, let openHere else { return }
        autoSuppressed.insert(peer.id)
        busyPeer = peer.name
        defer { busyPeer = nil }
        guard await ensurePaired(peer) else { return }
        guard await openHere(url) else { return }   // the controller's status says why
        // We play it ourselves now, so we aren't any device's remote.
        remote = nil
        if case .failed(let message) = await command(peer, "stop", ["url": url], timeout: 5) {
            // Playing here is what was asked for; the other device just keeps going.
            log.error("stop on \(peer.name, privacy: .public) failed: \(message, privacy: .public)")
        }
    }

    /// Take the remote's stream back to play here.
    func takeBack() async {
        guard let remote else { return }
        var peer = currentPeer(remote.peer)
        // Its advertisement may lag what we just sent it.
        if peer.url != remote.url {
            peer = Peer(id: peer.id, name: peer.name, platform: peer.platform, url: remote.url,
                        title: peer.title, auto: peer.auto, playing: true, endpoint: peer.endpoint)
        }
        await take(from: peer)
    }

    /// Stop the remote's stream and stop being its remote.
    func stopRemote() async {
        guard let remote else { return }
        let peer = currentPeer(remote.peer)
        autoSuppressed.insert(peer.id)
        busyPeer = peer.name
        defer { busyPeer = nil }
        switch await command(peer, "stop", ["url": remote.url], timeout: 5) {
        case .ok:
            self.remote = nil
        case .failed(let message) where message == Self.notPlayingError:
            self.remote = nil   // already stopped (or playing something else)
        case .failed(let message):
            // Still playing there, as far as we know: keep the controls.
            controller?.status = "Error: couldn't stop \(peer.name): \(message)"
        case .cancelled:
            break
        }
    }

    /// Stop being a remote; the other device keeps playing.
    func disconnect() {
        if let remote { autoSuppressed.insert(remote.peer.id) }
        remote = nil
    }

    private func currentPeer(_ peer: Peer) -> Peer {
        peers.first { $0.id == peer.id } ?? peer
    }

    // MARK: - Pairing (client)

    private enum Outcome {
        case ok([String: Any])
        case failed(String)
        case cancelled
    }

    /// A command that needs pairing: pairs first if needed, and once more if
    /// the peer has forgotten us.
    private func command(_ peer: Peer, _ op: String, _ args: [String: String], timeout: TimeInterval,
                         interactive: Bool = true) async -> Outcome {
        for _ in 0..<2 {
            if !interactive, !isPaired(peer) { return .failed("not paired") }
            guard await ensurePaired(peer) else { return .cancelled }
            var message = args
            message["op"] = op
            message["token"] = paired[peer.id]?.token
            switch await call(peer, message, timeout: timeout) {
            case .success(let reply) where reply["ok"] as? Bool == true:
                return .ok(reply)
            case .success(let reply) where reply["unpaired"] as? Bool == true:
                log.notice("\(peer.name, privacy: .public) forgot us; pairing again")
                forget(peer.id)
            case .success(let reply):
                return .failed(reply["error"] as? String ?? "refused")
            case .failure(let error):
                return .failed(error.localizedDescription)
            }
        }
        return .failed("pairing failed")
    }

    /// Pair with `peer` unless already paired: it shows a code, the user types
    /// it here (`codeRequestPeer` → `submitCode`). False if cancelled or wrong.
    private func ensurePaired(_ peer: Peer) async -> Bool {
        if isPaired(peer) { return true }
        // Claimed before the first await: two taps would otherwise both get past
        // this and the second continuation would replace (and leak) the first.
        guard !pairingInProgress else {
            controller?.status = "Error: finish pairing with \(codeRequestPeer ?? "the other device") first"
            return false
        }
        pairingInProgress = true
        defer { pairingInProgress = false }
        // Long enough to answer the Local Network prompt on first use.
        switch await call(peer, ["op": "pair_begin"], timeout: 30) {
        case .failure(let error):
            controller?.status = "Error: couldn't reach \(peer.name): \(error.localizedDescription)"
            return false
        case .success(let reply) where reply["ok"] as? Bool != true:
            controller?.status = "Error: couldn't pair with \(peer.name): \(reply["error"] as? String ?? "refused")"
            return false
        case .success:
            break
        }
        codeRequestPeer = peer.name
        let code = await withCheckedContinuation { codeContinuation = $0 }
        codeRequestPeer = nil
        guard let code = code?.trimmingCharacters(in: .whitespaces), !code.isEmpty else {
            _ = await call(peer, ["op": "pair_cancel"], timeout: 3)
            return false
        }
        switch await call(peer, ["op": "pair", "code": code], timeout: 5) {
        case .success(let reply):
            guard reply["ok"] as? Bool == true, let token = reply["token"] as? String else {
                controller?.status = "Error: pairing with \(peer.name) failed: \(reply["error"] as? String ?? "refused")"
                return false
            }
            paired[peer.id] = Pairing(name: peer.name, token: token)
            persistPaired()
            log.notice("paired with \(peer.name, privacy: .public)")
            return true
        case .failure(let error):
            controller?.status = "Error: pairing with \(peer.name) failed: \(error.localizedDescription)"
            return false
        }
    }

    /// The code the user typed for `codeRequestPeer`; nil cancels.
    func submitCode(_ code: String?) {
        let cont = codeContinuation
        codeContinuation = nil
        cont?.resume(returning: code)
    }

    private func call(_ peer: Peer, _ message: [String: String], timeout: TimeInterval) async -> Result<[String: Any], Error> {
        var message = message
        message["from"] = instanceID
        message["name"] = deviceName
        return await Result { try await Self.request(currentPeer(peer).endpoint, message, timeout: timeout) }
    }

    private func persistPaired() {
        if let data = try? JSONEncoder().encode(paired) {
            UserDefaults.standard.set(data, forKey: Self.pairedKey)
        }
    }

    // MARK: - Advertising

    private func currentTXT() -> [String: String] {
        var txt = ["id": instanceID, "p": Self.platform]
        if let controller, controller.player.hasStream, let url = controller.playingURL {
            txt["pl"] = "1"
            // A TXT entry is at most 255 bytes, "url=" included; a longer URL
            // is only "playing" (a remote keeps the URL it knows).
            if url.utf8.count <= Self.maxAdvertisedURL { txt["url"] = url }
            txt["t"] = Self.truncated(controller.title(for: url), bytes: 200)
        }
        if Self.isTVApp, autoEnabled, UIApplication.shared.applicationState == .active {
            txt["a"] = "1"
        }
        return txt
    }

    private static let maxAdvertisedURL = 240

    /// At most `bytes` of UTF-8, cut on a character boundary.
    private static func truncated(_ s: String, bytes: Int) -> String {
        var out = ""
        for ch in s {
            guard out.utf8.count + String(ch).utf8.count <= bytes else { break }
            out.append(ch)
        }
        return out
    }

    private func refreshAdvertisement() {
        let txt = currentTXT()
        guard txt != advertised else { return }
        advertised = txt
        listener?.service = makeService()
    }

    private func makeService() -> NWListener.Service {
        // No name: Bonjour uses the device's own (e.g. "Living Room"), as AirPlay
        // shows it, which apps can't read from UIDevice any more.
        NWListener.Service(name: nil, type: Self.serviceType, domain: nil,
                           txtRecord: NWTXTRecord(advertised))
    }

    private func startListener() {
        do {
            // Any free port: Bonjour carries it, and the Simulators share the Mac's ports.
            // Local network only: not, say, a phone's routable cellular IPv6 address.
            let params = NWParameters.tcp
            params.prohibitedInterfaceTypes = [.cellular]
            let listener = try NWListener(using: params)
            listener.service = makeService()
            listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
                guard case .add(let endpoint) = change, case .service(let name, _, _, _) = endpoint else { return }
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    self.registeredName = name
                    log.notice("advertised as \(name, privacy: .public)")
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.serve(conn) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.listening = true
                        log.notice("listening on \(listener.port?.rawValue ?? 0)")
                    case .failed(let error):
                        log.error("listener failed: \(error.localizedDescription, privacy: .public)")
                        self.listening = false
                        listener.cancel()
                        self.listener = nil
                        self.retryLater()
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            log.error("listen failed: \(error.localizedDescription, privacy: .public)")
            retryLater()
        }
    }

    private func startBrowser() {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.updatePeers(results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                if case .failed(let error) = state {
                    log.error("browser failed: \(error.localizedDescription, privacy: .public)")
                    browser.cancel()
                    self.browser = nil
                    self.peers = []
                    self.retryLater()
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private var retryScheduled = false

    private func retryLater() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.restartIfNeeded()
        }
    }

    private func restartIfNeeded() {
        guard controller != nil else { return }
        if listener == nil { startListener() }
        if browser == nil { startBrowser() }
    }

    private func updatePeers(_ results: Set<NWBrowser.Result>) {
        var byID: [String: Peer] = [:]
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint,
                  case .bonjour(let record) = result.metadata else { continue }
            let txt = record.dictionary
            guard let id = txt["id"], id != instanceID else { continue }
            // The same service can show up once per interface; any will do.
            byID[id] = Peer(id: id, name: name, platform: txt["p"] ?? "?",
                            url: txt["url"].flatMap { $0.isEmpty ? nil : $0 },
                            title: txt["t"], auto: txt["a"] == "1",
                            playing: txt["pl"] == "1" || txt["url"]?.isEmpty == false, endpoint: result.endpoint)
        }
        // A TV that left the foreground may be handed to again: once it's seen
        // advertising without `a=1`, or has been gone a while (not on a brief
        // gap in the results, e.g. while it re-advertises after a stop).
        let now = Date()
        for id in autoSuppressed {
            if let peer = byID[id] {
                suppressedMissingSince[id] = nil
                if !peer.auto { autoSuppressed.remove(id) }
            } else {
                let since = suppressedMissingSince[id] ?? now
                suppressedMissingSince[id] = since
                if now.timeIntervalSince(since) > 30 { autoSuppressed.remove(id) }
            }
        }
        suppressedMissingSince = suppressedMissingSince.filter { autoSuppressed.contains($0.key) }
        let sorted = byID.values.sorted { ($0.isTV ? 0 : 1, $0.name) < ($1.isTV ? 0 : 1, $1.name) }
        if sorted != peers { peers = sorted }
        followRemote()
        autoHandoffIfNeeded()
    }

    /// Keep the remote's chat on what it plays: follow a stream changed on the
    /// device itself, and stop being its remote once it stops. A device that
    /// drops off the network keeps its remote (e.g. a Wi-Fi blip).
    private func followRemote() {
        guard var r = remote, let peer = peers.first(where: { $0.id == r.peer.id }) else { return }
        r.peer = peer
        if let url = peer.url {
            if url == r.url {
                r.confirmed = true
            } else if r.confirmed {
                r.url = url
            }
        } else if peer.playing {
            // Playing a URL too long to advertise: ours, as far as we can tell.
            if r.url.utf8.count > Self.maxAdvertisedURL { r.confirmed = true }
        } else if r.confirmed {
            remote = nil
            controller?.status = "Stopped on \(peer.name)"
            return
        }
        if r != remote { remote = r }
    }

    // MARK: - Serving requests

    private func serve(_ conn: NWConnection) {
        conn.start(queue: .main)
        // Don't let a silent client hold the connection open.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { conn.cancel() }
        Self.readLine(conn) { [weak self] result in
            Task { @MainActor in
                guard let self, case .success(let line) = result else { return conn.cancel() }
                let reply = await self.handle(line)
                let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
                conn.send(content: data + Data("\n".utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private static let codeLifetime: TimeInterval = 120
    private static let maxCodeAttempts = 3
    /// After a code runs out of attempts, no new one for this long, so the
    /// 10,000 codes can't be worked through a few guesses at a time.
    private static let lockout: TimeInterval = 30
    private var pairingLockedUntil = Date.distantPast
    /// Wrong codes since the last successful pairing, across codes and
    /// requesters: every `maxCodeAttempts` of them locks pairing out, for
    /// twice as long each time (up to an hour).
    private var failedGuesses = 0

    private func handle(_ line: Data) async -> [String: Any] {
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: String],
              let op = message["op"], let from = message["from"], !from.isEmpty else {
            return ["ok": false, "error": "bad request"]
        }
        let name = String((message["name"] ?? "Unknown device").prefix(64))
        let url = message["url"]
        #if DEBUG
        DebugServer.shared.append(String(format: "%.3f handoff %@ from %@ %@",
                                         Date().timeIntervalSince1970, op, name, url ?? ""))
        #endif
        switch op {
        case "pair_begin":
            guard Date() >= pairingLockedUntil else {
                return ["ok": false, "error": "too many wrong codes; try again shortly"]
            }
            // Don't let another device replace a code someone is typing in.
            if let shown = shownCode, shown.from != from, shown.expires > Date() {
                return ["ok": false, "error": "another device is pairing; try again shortly"]
            }
            let code = String(format: "%04d", Int.random(in: 0..<10_000))
            shownCode = ShownCode(code: code, from: from, name: name, expires: Date() + Self.codeLifetime)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.codeLifetime) { [weak self] in
                guard let self, self.shownCode?.code == code, self.shownCode?.from == from else { return }
                self.shownCode = nil
            }
            return ["ok": true]
        case "pair_cancel":
            if shownCode?.from == from { shownCode = nil }
            return ["ok": true]
        case "pair":
            guard var shown = shownCode, shown.from == from, shown.expires > Date() else {
                return ["ok": false, "error": "no pairing in progress; try again"]
            }
            guard Self.constantTimeEqual(message["code"] ?? "", shown.code) else {
                shown.attempts += 1
                failedGuesses += 1
                // A few guesses at 1 in 10,000, then a lockout that doubles each
                // time: a new code doesn't reset it.
                if failedGuesses % Self.maxCodeAttempts == 0 {
                    shownCode = nil
                    let rounds = failedGuesses / Self.maxCodeAttempts
                    pairingLockedUntil = Date() + min(3600, Self.lockout * pow(2, Double(rounds - 1)))
                } else {
                    shownCode = shown
                }
                return ["ok": false, "error": shownCode == nil ? "wrong code; start again" : "wrong code"]
            }
            shownCode = nil
            failedGuesses = 0
            let token = Self.randomToken()
            paired[from] = Pairing(name: name, token: token)
            persistPaired()
            log.notice("paired with \(name, privacy: .public)")
            return ["ok": true, "token": token]
        case "state":
            return ["ok": true, "advertised": advertised]
        case "play", "stop":
            guard let pairing = paired[from], Self.constantTimeEqual(message["token"] ?? "", pairing.token) else {
                return ["ok": false, "unpaired": true, "error": "not paired"]
            }
            if pairing.name != name { paired[from]?.name = name; persistPaired() }
            return op == "play" ? await handlePlay(url) : handleStop(url)
        default:
            return ["ok": false, "error": "unknown op \(op)"]
        }
    }

    private func handlePlay(_ url: String?) async -> [String: Any] {
        guard let url, url.count <= 2048, let parsed = URL(string: url), parsed.scheme != nil,
              let openHere else { return ["ok": false, "error": "bad url"] }
        log.notice("play request for \(url, privacy: .public)")
        let ok = await openHere(url)
        // We play it ourselves now, so we aren't anyone's remote.
        if ok { remote = nil }
        return ok ? ["ok": true] : ["ok": false, "error": controller?.status ?? "couldn't play"]
    }

    private func handleStop(_ url: String?) -> [String: Any] {
        guard let controller else { return ["ok": false, "error": "not ready"] }
        // Only the stream the requester saw us playing, not one started since.
        guard controller.player.hasStream, controller.playingURL == url else {
            return ["ok": false, "error": Self.notPlayingError]
        }
        controller.stop()
        return ["ok": true]
    }

    private static let notPlayingError = "not playing that stream"

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            fatalError("SecRandomCopyBytes failed")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: - Wire

    private nonisolated static let maxLine = 64 * 1024
    nonisolated static let timedOut = "timed out"

    /// Read up to the first newline (or the end of the stream).
    private nonisolated static func readLine(_ conn: NWConnection, _ buffer: Data = Data(),
                                             _ completion: @escaping (Result<Data, Error>) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: maxLine) { data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let nl = buffer.firstIndex(of: 0x0A) {
                completion(.success(buffer[..<nl]))
            } else if let error {
                completion(.failure(error))
            } else if done {
                completion(buffer.isEmpty ? .failure(HandoffError("connection closed")) : .success(buffer))
            } else if buffer.count > maxLine {
                completion(.failure(HandoffError("request too long")))
            } else {
                readLine(conn, buffer, completion)
            }
        }
    }

    struct HandoffError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Resumes a continuation once, whichever of reply, failure or timeout comes first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<[String: Any], Error>?
        private let conn: NWConnection
        init(_ cont: CheckedContinuation<[String: Any], Error>, _ conn: NWConnection) {
            self.cont = cont
            self.conn = conn
        }
        func finish(_ result: Result<[String: Any], Error>) {
            lock.lock()
            let cont = self.cont
            self.cont = nil
            lock.unlock()
            guard let cont else { return }
            conn.cancel()
            cont.resume(with: result)
        }
    }

    /// One request/response exchange with a peer.
    private nonisolated static func request(_ endpoint: NWEndpoint, _ message: [String: String],
                                            timeout: TimeInterval) async throws -> [String: Any] {
        let payload = try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8)
        let conn = NWConnection(to: endpoint, using: .tcp)
        return try await withCheckedThrowingContinuation { cont in
            let once = Once(cont, conn)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, completion: .contentProcessed { error in
                        if let error { once.finish(.failure(error)) }
                    })
                    readLine(conn) { result in
                        once.finish(result.flatMap { line in
                            guard let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                                return .failure(HandoffError("bad reply"))
                            }
                            return .success(reply)
                        })
                    }
                case .failed(let error):
                    once.finish(.failure(error))
                case .waiting(let error):
                    // Refused (the app was closed): NWConnection would keep retrying.
                    // Otherwise (e.g. the Local Network prompt is up) wait for the timeout.
                    if case .posix(let code) = error, code == .ECONNREFUSED {
                        once.finish(.failure(error))
                    }
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.finish(.failure(HandoffError(timedOut))) }
        }
    }

    // MARK: - Debug

    #if DEBUG
    func debugState() -> [String: Any] {
        [
            "listening": listening,
            "port": listener?.port.map { Int($0.rawValue) } as Any,
            "id": instanceID,
            "name": deviceName,
            "advertised": advertised,
            "busy_peer": busyPeer as Any,
            "shown_code": shownCode.map { ["code": $0.code, "name": $0.name] } as Any,
            "code_request_peer": codeRequestPeer as Any,
            "paired": paired.mapValues { $0.name },
            "auto_enabled": autoEnabled,
            "auto_target": autoTarget?.name as Any,
            "auto_suppressed": Array(autoSuppressed),
            "remote": remote.map { ["peer": $0.peer.name, "url": $0.url, "confirmed": $0.confirmed] } as Any,
            "peers": peers.map {
                ["name": $0.name, "id": $0.id, "platform": $0.platform, "url": $0.url as Any,
                 "title": $0.title as Any, "auto": $0.auto, "paired": isPaired($0)]
            },
        ]
    }

    /// Debug actions shared by both apps; false if `name` isn't one.
    /// Commands that pair first return once the code prompt is up (answer it
    /// with `handoff_code`), so they run in the background.
    func debugAction(_ name: String, _ args: [String: Any]) throws -> Bool {
        let peerName = args["peer"] as? String
        switch name {
        case "handoff_send":
            let peer = try debugPeer(peerName)
            Task { await send(to: peer) }
        case "handoff_take":
            let peer = try debugPeer(peerName)
            Task { await take(from: peer) }
        case "handoff_attach":
            let peer = try debugPeer(peerName)
            Task { await attach(to: peer) }
        case "handoff_take_back": Task { await takeBack() }
        case "handoff_stop": Task { await stopRemote() }
        case "handoff_disconnect": disconnect()
        case "handoff_code": submitCode(args["code"] as? String)
        case "handoff_forget":
            forget(try debugPeer(peerName).id)
        default: return false
        }
        return true
    }

    static let debugActions = ["handoff_send {peer?}", "handoff_take {peer?}", "handoff_attach {peer?}",
                               "handoff_take_back", "handoff_stop", "handoff_disconnect",
                               "handoff_code {code}", "handoff_forget {peer?}"]

    /// The peer named `name`, or the first one (TVs first).
    private func debugPeer(_ name: String?) throws -> Peer {
        guard let peer = name.map({ n in peers.first { $0.name == n } }) ?? peers.first else {
            throw HandoffError(name.map { "no peer named \($0)" } ?? "no peers found")
        }
        return peer
    }
    #endif
}
