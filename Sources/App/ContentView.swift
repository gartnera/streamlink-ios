import SwiftUI
import AVFoundation
import MediaPlayer

/// How the player is presented over the browse page.
enum PlayerPresentation {
    case full   // video (with quality dropdown) + chat webview
    case mini   // small in-app PiP floating at the bottom
}

struct ContentView: View {
    @StateObject private var controller = StreamController()
    @ObservedObject private var handoff = Handoff.shared
    @AppStorage("quick_quality") private var quickQuality = "best"
    @State private var presentation: PlayerPresentation = .full
    @GestureState private var dragY: CGFloat = 0
    @State private var showDiagnostics = false
    /// True while the keyboard is up (e.g. typing in chat) — we then collapse the
    /// video/quality chrome so the chat webview fills the space above the keyboard.
    @State private var keyboardVisible = false
    /// Height of the on-screen keyboard, used to inset the chat above it (SwiftUI's
    /// automatic avoidance doesn't fire for a WKWebView first responder).
    @State private var keyboardHeight: CGFloat = 0
    /// Running as an iOS app on an Apple silicon Mac ("Designed for iPad").
    private static let isOnMac = ProcessInfo.processInfo.isiOSAppOnMac

    // Mini-player dimensions (16:9).
    private let miniWidth: CGFloat = 168
    private var miniHeight: CGFloat { (miniWidth * 9 / 16).rounded() }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                // Main page — interactive whenever the player isn't full.
                BrowseView(
                    controller: controller,
                    openStream: openStream,
                    showDiagnostics: { showDiagnostics = true }
                )
                .allowsHitTesting(!((controller.player.hasStream || handoff.remote != nil) && presentation == .full))

                if controller.player.hasStream {
                    playerOverlay(geo)
                } else if let remote = handoff.remote {
                    // Playing on another device (a TV): chat only, and streams
                    // opened here go there.
                    remoteOverlay(geo, remote)
                }
            }
        }
        .modifier(HandoffPrompts(active: !showDiagnostics))
        // Keep `geo` at full height when the keyboard shows (SwiftUI would
        // otherwise shrink the GeometryReader); we inset the chat manually via
        // keyboardHeight, so this avoids double-counting and the webview overflow.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView(onAuthChange: {
                controller.loginChanged()
                Task { await controller.refreshFollowed() }
            })
                .modifier(HandoffPrompts())
        }
        .onChange(of: controller.player.hasStream) { hasStream in
            // Test hook: launch with `--mini` to show a new stream in the mini player.
            let mini = ProcessInfo.processInfo.arguments.contains("--mini")
            if hasStream { withAnimation(spring) { presentation = mini ? .mini : .full } }
        }
        .onChange(of: handoff.remote?.peer.id) { id in
            guard id != nil else { return }
            // E.g. auto handoff from the add field: its keyboard would cover the chat.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            withAnimation(spring) { presentation = .full }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notif in
            // On macOS there's no on-screen keyboard to make room for, but the
            // notifications still fire for the hardware keyboard — ignore them.
            guard !Self.isOnMac else { return }
            let h = (notif.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue.height ?? 0
            withAnimation(.easeOut(duration: 0.25)) {
                keyboardHeight = h
                keyboardVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            guard !Self.isOnMac else { return }
            withAnimation(.easeOut(duration: 0.25)) { keyboardVisible = false }
        }
        .task { handoff.start(controller: controller, open: openHere) }
        .task { await SmokeTest.runIfRequested(controller: controller) }
        // Test hook: launch with `--show-info` to open the Settings sheet.
        .task { if ProcessInfo.processInfo.arguments.contains("--show-info") { showDiagnostics = true } }
        #if DEBUG
        .task { registerDebugHooks() }
        #endif
    }

    // MARK: - Player overlay

    @ViewBuilder
    private func playerOverlay(_ geo: GeometryProxy) -> some View {
        let frame = playerFrame(geo)
        let fullVideoH = (geo.size.width * 9 / 16).rounded()
        let progress = dragProgress
        let full = presentation == .full
        let chromeOpacity = full ? 1 - progress : 0
        let wide = isWide(geo)
        // While typing in chat, collapse the video + quality bar so the webview
        // gets the full height above the keyboard. Side-by-side, the chat column
        // is already full height, so the video stays.
        let videoHidden = full && keyboardVisible && !wide

        // Full-mode backdrop + chrome. Always in the tree (so the player keeps a
        // stable position/identity), just faded out and non-interactive in mini.
        Color(.systemBackground)
            .ignoresSafeArea()
            .opacity(chromeOpacity)
            .allowsHitTesting(full)

        // Inset the chat above the keyboard. Stacked, that's the keyboard height
        // minus the bottom safe area, which the keyboard already covers; side by
        // side, chat runs into the bottom safe area, so the whole keyboard height.
        let kbInset: CGFloat = wide
            ? (keyboardVisible ? keyboardHeight : 0)
            : (videoHidden ? max(0, keyboardHeight - geo.safeAreaInsets.bottom) : 0)

        // Desktop / landscape: video on the left, chat on the right; otherwise
        // chat below the video. One AnyLayout (not an if/else of stacks) keeps the
        // chat webview's identity across rotation, so it isn't rebuilt and reloaded.
        let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            if !videoHidden {
                // Reserve the video area — no header above.
                Color.clear.frame(width: wide ? geo.size.width - chatColumnWidth(geo) : nil,
                                  height: wide ? nil : fullVideoH)
            }
            if wide { Divider() }
            ChatView(url: controller.chatURL)
                .padding(.bottom, kbInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Side by side, the chat column is full height: down through the home
        // indicator area too, which on a landscape phone is 20pt of short screen.
        // (An edge set, not a conditional modifier, so the webview keeps its identity.)
        .ignoresSafeArea(.container, edges: wide ? .bottom : [])
        .opacity(chromeOpacity)
        .allowsHitTesting(full)

        // The single shared player instance — a constant id keeps it alive as its
        // frame animates between full and mini, so playback is never interrupted.
        PlayerView(model: controller.player)
            .frame(width: frame.width, height: videoHidden ? 0 : frame.height)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: presentation == .mini ? 12 : 0))
            .shadow(color: .black.opacity(presentation == .mini ? 0.3 : 0),
                    radius: 8, y: 4)
            .scaleEffect(full ? 1 - progress * 0.08 : 1, anchor: .top)
            .opacity(videoHidden ? 0 : 1)
            .offset(x: frame.minX, y: frame.minY + (full ? dragY : 0))
            .simultaneousGesture(pullDownGesture)
            .allowsHitTesting(!videoHidden)
            .id("sharedPlayer")

        // Quality dropdown over the video. It shows and hides with AVKit's own
        // controls, and stays up while a quality is loading.
        if full, !videoHidden, !controller.qualities.isEmpty {
            let menuShown = controller.player.controlsVisible || controller.busy || handoff.busyPeer != nil
            qualityMenu
                .frame(width: frame.width, alignment: .center)
                .offset(x: frame.minX, y: frame.minY + 10 + (full ? dragY : 0))
                .opacity((menuShown ? 1 : 0) * chromeOpacity)
                .allowsHitTesting(menuShown)
                .animation(.easeInOut(duration: 0.2), value: menuShown)
        }

        if presentation == .mini {
            // Audio-only streams have no video, so show artwork in the mini player
            // instead of a black frame (full mode keeps the plain player + chat).
            if controller.player.isAudioOnly {
                AudioArtworkView()
                    .frame(width: frame.width, height: frame.height)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .offset(x: frame.minX, y: frame.minY)
                    .allowsHitTesting(false)
            }

            // AVPlayerViewController swallows taps (it shows its own transport
            // controls), so a transparent catcher on top handles tap-to-expand.
            Color.clear
                .contentShape(Rectangle())
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
                .onTapGesture { expand() }

            miniCloseButton(geo, videoFrame: frame)
        }

        // Reconnect / failure overlay over the video area (full mode only).
        if full, !videoHidden, controller.player.playbackFailed || controller.player.isReconnecting {
            ZStack {
                if controller.player.playbackFailed {
                    Color.black.opacity(0.7)
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle).foregroundStyle(.yellow)
                        Text("Playback failed").font(.headline).foregroundStyle(.white)
                        Button { controller.player.retry() } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Color.black.opacity(0.5)
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("Reconnecting…").font(.footnote).foregroundStyle(.white)
                    }
                }
            }
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
            .allowsHitTesting(controller.player.playbackFailed)
        }
    }

    /// Quality, and (with Streamlink open on another device) Play on that
    /// device: in one menu, since AVKit's own controls (AirPlay, PiP, mute)
    /// take the video's corners.
    private var qualityMenu: some View {
        Menu {
            if !handoff.peers.isEmpty {
                // Hands the stream and its chat to the other app; unlike AirPlay,
                // which mirrors this player's video.
                Section("Play in Streamlink on") {
                    ForEach(handoff.peers) { peer in
                        Button {
                            Task { await handoff.send(to: peer) }
                        } label: {
                            Label(peer.name, systemImage: peer.symbol)
                        }
                    }
                }
            }
            Picker("Quality", selection: Binding(
                get: { controller.selectedQuality },
                set: { quality in Task { await controller.play(quality: quality) } }
            )) {
                ForEach(controller.qualities, id: \.self) { quality in   // best, audio_only, then best → worst
                    Text(controller.displayName(for: quality)).tag(quality)
                }
            }
        } label: {
            HStack(spacing: 5) {
                if controller.busy || handoff.busyPeer != nil {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if let peer = handoff.peers.first {
                    // This menu can also play on that device.
                    Image(systemName: peer.symbol)
                        .font(.caption.weight(.semibold))
                }
                Text(controller.displayName(for: controller.selectedQuality))
                    .font(.footnote.weight(.semibold))
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.55), in: Capsule())
        }
        .disabled(controller.busy || handoff.busyPeer != nil)
    }

    // MARK: - Remote (playing on another device)

    @ViewBuilder
    private func remoteOverlay(_ geo: GeometryProxy, _ remote: Handoff.Remote) -> some View {
        let full = presentation == .full
        let kbInset = keyboardVisible ? max(0, keyboardHeight - geo.safeAreaInsets.bottom) : 0
        VStack(spacing: 0) {
            remoteHeader(remote)
            Divider()
            ChatView(url: StreamController.chatURL(for: remote.url))
                .padding(.bottom, kbInset)
        }
        .background(Color(.systemBackground))
        .opacity(full ? 1 : 0)
        .allowsHitTesting(full)

        if !full {
            remoteMiniBar(remote)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(12)
        }
    }

    /// Our saved name for it, else the one the device advertises, else from the URL.
    private func remoteTitle(_ remote: Handoff.Remote) -> String {
        if controller.saved.contains(where: { $0.url == remote.url }) { return controller.title(for: remote.url) }
        if remote.peer.url == remote.url, let title = remote.peer.title, !title.isEmpty { return title }
        return StreamController.defaultName(for: remote.url)
    }

    private func remoteHeader(_ remote: Handoff.Remote) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: remote.peer.symbol)
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(remoteTitle(remote)).font(.headline).lineLimit(1)
                    Text("Playing on \(remote.peer.name)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if handoff.busyPeer != nil || controller.busy { ProgressView() }
                Button {
                    withAnimation(spring) { presentation = .mini }
                } label: {
                    Image(systemName: "chevron.down").font(.title3.weight(.semibold))
                }
                .accessibilityLabel("Browse streams")
            }
            HStack(spacing: 10) {
                Button {
                    Task { await handoff.takeBack() }
                } label: {
                    Label("Play here", systemImage: "iphone")
                }
                Button(role: .destructive) {
                    Task { await handoff.stopRemote() }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                Spacer(minLength: 0)
                Button("Disconnect") { handoff.disconnect() }
                    .font(.footnote)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(handoff.busyPeer != nil)
            if let message = remoteStatus {
                Text(message).font(.footnote).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// A failed command, shown in the remote header (the browse banner is covered).
    private var remoteStatus: String? {
        let s = controller.status
        return ["Error", "Cannot play", "No streams"].contains { s.hasPrefix($0) } ? s : nil
    }

    private func remoteMiniBar(_ remote: Handoff.Remote) -> some View {
        HStack(spacing: 10) {
            Image(systemName: remote.peer.symbol).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(remoteTitle(remote)).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("On \(remote.peer.name) · pick a stream to play it there")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if handoff.busyPeer != nil { ProgressView() }
            Button {
                handoff.disconnect()
            } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
            }
            .accessibilityLabel("Disconnect")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
        .contentShape(Rectangle())
        .onTapGesture { expand() }
    }

    private func miniCloseButton(_ geo: GeometryProxy, videoFrame: CGRect) -> some View {
        Button {
            withAnimation(spring) { controller.stop() }
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.title3)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.6))
        }
        .offset(x: videoFrame.maxX - 14, y: videoFrame.minY - 10)
    }

    // MARK: - Geometry

    private func playerFrame(_ geo: GeometryProxy) -> CGRect {
        let w = geo.size.width
        switch presentation {
        case .full where isWide(geo):
            // Fill the left column; AVKit letterboxes.
            return CGRect(x: 0, y: 0, width: w - chatColumnWidth(geo), height: geo.size.height)
        case .full:
            return CGRect(x: 0, y: 0, width: w, height: (w * 9 / 16).rounded())
        case .mini:
            return CGRect(x: w - miniWidth - 12,
                          y: geo.size.height - miniHeight - 12,
                          width: miniWidth, height: miniHeight)
        }
    }

    /// Landscape / desktop-sized windows put chat beside the video instead of below.
    private func isWide(_ geo: GeometryProxy) -> Bool {
        geo.size.width > geo.size.height && geo.size.width >= 700
    }

    private func chatColumnWidth(_ geo: GeometryProxy) -> CGFloat {
        // A phone in landscape is short, so the video is width-limited: every
        // point of chat width comes out of the video. Keep chat narrow there.
        geo.size.height < 500
            ? min(340, max(280, (geo.size.width * 0.34).rounded()))
            : min(456, max(360, (geo.size.width * 0.36).rounded()))
    }

    /// 0 → not dragging, 1 → dragged far enough to collapse.
    private var dragProgress: CGFloat {
        guard presentation == .full, dragY > 0 else { return 0 }
        return min(dragY / 260, 1)
    }

    private var spring: Animation { .spring(response: 0.35, dampingFraction: 0.85) }

    // MARK: - Gestures / transitions

    private var pullDownGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragY) { value, state, _ in
                if presentation == .full, value.translation.height > 0 {
                    state = value.translation.height
                }
            }
            .onEnded { value in
                if presentation == .full, value.translation.height > 120 {
                    withAnimation(spring) { presentation = .mini }
                }
            }
    }

    private func expand() {
        withAnimation(spring) { presentation = .full }
    }

    private func openStream(_ url: String, _ quality: String) {
        // One handoff at a time: one in flight would act on what it started with.
        guard handoff.busyPeer == nil else {
            controller.status = "Error: still handing off to \(handoff.busyPeer ?? "another device"); try again in a moment"
            return
        }
        // Driving another device: play it there (at its own quality).
        if handoff.remote != nil {
            // The add field's keyboard would cover the remote's chat.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            Task {
                await handoff.playOnRemote(url)
                withAnimation(spring) { presentation = .full }
            }
            return
        }
        Task {
            // A paired TV with its app open takes it, if both have that on.
            if await handoff.openOnAutoTarget(url) { return }
            await controller.open(url: url, quality: quality)
            if controller.player.hasStream {
                withAnimation(spring) { presentation = .full }
            }
        }
    }

    /// Open `url` here at the quick quality (for handoff); whether it plays.
    private func openHere(_ url: String) async -> Bool {
        await controller.open(url: url, quality: quickQuality)
        let ok = controller.player.hasStream && controller.playingURL == url
        if ok { withAnimation(spring) { presentation = .full } }
        return ok
    }

    // MARK: - Debug server

    #if DEBUG
    private static let debugActions = [
        "open {url, quality?}", "play {quality}", "stop", "retry", "mini", "full",
        "settings {show?}", "setting {key, value}", "save {url, name?}", "unsave {url}",
        "refresh_followed",
    ] + Handoff.debugActions

    /// Expose navigation + state to `DebugServer`, and start it if enabled
    /// (`--debug-server` or Settings → Developer, which can also start it later).
    private func registerDebugHooks() {
        DebugServer.shared.app = .init(state: debugState, perform: debugAction)
        if DebugServer.enabled { DebugServer.shared.start() }
    }

    private func debugState() -> [String: Any] {
        let p = controller.player
        let item = p.player.currentItem
        var player: [String: Any] = [
            "has_stream": p.hasStream, "audio_only": p.isAudioOnly, "reconnecting": p.isReconnecting,
            "failed": p.playbackFailed, "controls_visible": p.controlsVisible,
            "video_height": p.videoHeight as Any, "rate": p.player.rate,
            "time_control": ["paused", "waiting", "playing"][p.player.timeControlStatus.rawValue],
            "item_status": item.map { ["unknown", "ready", "failed"][$0.status.rawValue] } as Any,
            "item_error": item?.error?.localizedDescription as Any,
            "latency": p.latency as Any,
            "configured_live_offset": item.map { $0.configuredTimeOffsetFromLive.seconds }
                .flatMap { $0.isFinite ? $0 : nil } as Any,
            "recommended_live_offset": item.map { $0.recommendedTimeOffsetFromLive.seconds }
                .flatMap { $0.isFinite ? $0 : nil } as Any,
        ]
        if let ev = item?.accessLog()?.events.last {
            player["observed_kbps"] = Int(ev.observedBitrate / 1000)
            player["indicated_kbps"] = Int(ev.indicatedBitrate / 1000)
            player["stalls"] = ev.numberOfStalls
        }
        let settingKeys = ["quick_quality", "browse_tab", "twitch_low_latency", "auto_quality", "cap_720_on_cellular",
                           "audio_only_in_background", "audio_only_on_resume", "chat_betterttv", ChatSettings.oledKey]
        return [
            "presentation": presentation == .full ? "full" : "mini",
            "handoff": handoff.debugState(),
            "settings_shown": showDiagnostics,
            "keyboard_visible": keyboardVisible,
            "url": controller.urlText, "status": controller.status, "busy": controller.busy,
            "plugin": controller.pluginName as Any, "qualities": controller.qualities,
            "selected_quality": controller.selectedQuality,
            "quality_label": controller.displayName(for: controller.selectedQuality),
            "chat_url": controller.chatURL?.absoluteString as Any,
            "chat_webview_url": DebugServer.shared.webViewURL as Any,
            "saved": controller.saved.map { ["name": $0.name, "url": $0.url] },
            "followed_live": controller.followedLive.map { $0.map { ["login": $0.login, "viewers": $0.viewers] } } as Any,
            "followed_error": controller.followedError as Any,
            "player": player,
            "watch_events": controller.watchReporter.debugState,
            "settings": Dictionary(uniqueKeysWithValues: settingKeys.map {
                ($0, UserDefaults.standard.object(forKey: $0) ?? NSNull())
            }),
            "actions": Self.debugActions,
        ]
    }

    private func debugAction(_ name: String, _ args: [String: Any]) async throws {
        func arg(_ key: String) throws -> String {
            guard let v = args[key] as? String, !v.isEmpty else { throw DebugServer.ActionError("missing \"\(key)\"") }
            return v
        }
        if try handoff.debugAction(name, args) { return }
        switch name {
        case "open":
            showDiagnostics = false
            await controller.open(url: try arg("url"), quality: args["quality"] as? String ?? "best")
            if controller.player.hasStream { withAnimation(spring) { presentation = .full } }
        case "play":
            await controller.play(quality: try arg("quality"))
        case "stop":
            withAnimation(spring) { controller.stop() }
        case "retry":
            controller.player.retry()
        case "mini", "full":
            guard controller.player.hasStream else { throw DebugServer.ActionError("no stream playing") }
            withAnimation(spring) { presentation = name == "mini" ? .mini : .full }
        case "settings":
            showDiagnostics = args["show"] as? Bool ?? true
        case "setting":
            let key = try arg("key")
            if let value = args["value"], !(value is NSNull) {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        case "save":
            controller.add(url: try arg("url"), name: args["name"] as? String)
        case "unsave":
            let url = try arg("url")
            guard let stream = controller.saved.first(where: { $0.url == url }) else {
                throw DebugServer.ActionError("not saved: \(url)")
            }
            controller.remove(stream)
        case "refresh_followed":
            await controller.refreshFollowed()
        default:
            throw DebugServer.ActionError("unknown action \"\(name)\"; one of: \(Self.debugActions.joined(separator: ", "))")
        }
    }
    #endif
}

/// The Settings sheet.
struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    /// Called once a login or logout has finished.
    var onAuthChange: () -> Void = {}
    @State private var loggedIn = false
    @State private var showLogin = false
    private let services = Services.current
    @AppStorage("twitch_low_latency") private var lowLatency = false
    @AppStorage("audio_only_in_background") private var audioOnlyInBackground = false
    @AppStorage("audio_only_on_resume") private var audioOnlyOnResume = false
    @AppStorage("cap_720_on_cellular") private var cap720OnCellular = true
    @AppStorage("auto_quality") private var autoQuality = false
    @AppStorage("chat_betterttv") private var betterTTV = true
    @AppStorage(ChatSettings.oledKey) private var oledChat = false
    @AppStorage(TwitchWatchReporter.settingKey) private var watchEvents = false
    #if DEBUG
    @AppStorage(DebugServer.settingKey) private var debugServer = false
    #endif

    var body: some View {
        NavigationStack {
            List {
                // Only what this build's services support (see Services).
                if services.auth.canLogIn { accountSection }
                playbackSection
                if services.chat != nil { chatSection }
                PairedDevicesSection()
                #if DEBUG
                developerSection
                #endif
                Section("About") {
                    LabeledContent("Version", value: appVersion)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task { loggedIn = await services.auth.isLoggedIn() }
            .sheet(isPresented: $showLogin, onDismiss: {
                Task {
                    loggedIn = await services.auth.isLoggedIn()
                    onAuthChange()
                }
            }) {
                services.auth.loginView()
            }
        }
    }

    private var accountSection: some View {
        Section {
            // A Label (like the buttons below) so the icons and text line up.
            Label {
                Text(loggedIn ? "Logged in to Twitch" : "Not logged in")
            } icon: {
                Image(systemName: loggedIn ? "checkmark.seal.fill" : "person.crop.circle")
                    .foregroundStyle(loggedIn ? .green : .secondary)
            }
            Button {
                showLogin = true
            } label: {
                Label(loggedIn ? "Manage Twitch login" : "Log in to Twitch",
                      systemImage: "person.crop.circle.badge.plus")
            }
            if loggedIn {
                Button(role: .destructive) {
                    Task {
                        await services.auth.logout()
                        loggedIn = await services.auth.isLoggedIn()
                        onAuthChange()
                    }
                } label: {
                    Label("Log out", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            if loggedIn {
                SettingToggle("Count me as watching",
                              "Tells Twitch you're watching, for channel points, drops and gift subs.",
                              isOn: $watchEvents)
            }
        } header: {
            Text("Account")
        } footer: {
            Text("Enables subscriber quality and fewer ads. Your login stays on-device. "
                 + "\"Count me as watching\" uses an unofficial Twitch API and may stop working.")
        }
    }

    private var playbackSection: some View {
        Section("Playback") {
            SettingToggle("Twitch low latency", "Reduces stream delay.", isOn: $lowLatency)
            SettingToggle("Auto quality", "Best adapts to your connection.", isOn: $autoQuality)
            SettingToggle("Limit to 720p on cellular", "Best/Auto open at 720p on mobile data.",
                          isOn: $cap720OnCellular)
            SettingToggle("Audio-only in background", "Drops video when you leave the app. Auto always does.",
                          isOn: $audioOnlyInBackground)
            SettingToggle("Stay audio-only on resume", "Pick a quality to turn video back on.",
                          isOn: $audioOnlyOnResume)
                .disabled(!audioOnlyInBackground)
        }
    }

    private var chatSection: some View {
        Section("Chat") {
            SettingToggle("BetterTTV in chat", "BTTV/FFZ/7TV emotes, from cdn.betterttv.net.",
                          isOn: $betterTTV)
            SettingToggle("OLED black background", "Pure black instead of Twitch's dark grey.",
                          isOn: $oledChat)
        }
    }

    #if DEBUG
    private var developerSection: some View {
        Section {
            SettingToggle("Debug server", "HTTP API into app internals, port \(DebugServer.port.rawValue).",
                          isOn: $debugServer)
                .onChange(of: debugServer) { on in
                    if on {
                        DebugServer.shared.start()
                    } else if !DebugServer.launchEnabled {
                        DebugServer.shared.stop()
                    }
                }
            if debugServer || DebugServer.launchEnabled, !DebugServer.loopbackOnly {
                let base = "http://\(DebugServer.addresses.first ?? "<device-ip>"):\(DebugServer.port.rawValue)"
                LabeledContent("Address", value: base)
                    .font(.caption.monospaced())
                LabeledContent("Token", value: DebugServer.token)
                    .font(.caption.monospaced())
                Button {
                    UIPasteboard.general.string = "curl -H 'X-Debug-Token: \(DebugServer.token)' \(base)/state"
                } label: {
                    Label("Copy curl command", systemImage: "doc.on.doc")
                }
            }
        } header: {
            Text("Developer")
        } footer: {
            Text(DebugServer.loopbackOnly ? "Listens on localhost only."
                 : "Reachable from your local network with the token.")
        }
    }
    #endif

    private var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }
}

/// A settings toggle with a one-line description under its title.
private struct SettingToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    init(_ title: String, _ detail: String, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
