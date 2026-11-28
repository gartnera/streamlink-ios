import SwiftUI

/// The tvOS main page: add a channel, open saved streams, settings. A playing
/// stream covers it full screen; Menu/Back closes the player and stops it.
struct TVContentView: View {
    @StateObject private var controller = StreamController()
    @ObservedObject private var handoff = Handoff.shared
    @StateObject private var chatRemote = ChatRemote()
    @State private var showPlayer = false
    @State private var started = false
    @State private var newURL = ""
    @AppStorage("quick_quality") private var quickQuality = "best"

    var body: some View {
        NavigationStack {
            List {
                nearbySection
                addSection
                savedSection
                if !controller.status.isEmpty {
                    Section {
                        Text(controller.status).foregroundStyle(.secondary)
                    }
                }
                Section {
                    NavigationLink {
                        TVSettingsView()
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
            .navigationTitle("Streamlink")
            .overlay {
                if controller.busy { ProgressView().controlSize(.large) }
            }
        }
        .modifier(HandoffPrompts(active: !showPlayer))
        .fullScreenCover(isPresented: $showPlayer, onDismiss: { controller.stop() }) {
            TVPlayerScreen(controller: controller, remote: chatRemote)
                .modifier(HandoffPrompts())
        }
        .onChange(of: controller.player.hasStream) { _, hasStream in showPlayer = hasStream }
        // Once, in an unstructured task: the player cover can make this view
        // disappear, which would cancel a .task (and rerun it on return).
        .onAppear {
            guard !started else { return }
            started = true
            handoff.start(controller: controller, open: openHere)
            Task { await SmokeTest.runIfRequested(controller: controller) }
            #if DEBUG
            registerDebugHooks()
            #endif
        }
    }

    private var addSection: some View {
        Section("Add a stream") {
            TextField("Twitch channel or URL", text: $newURL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit(playNew)
            if !newURL.isEmpty {
                Button(action: playNew) {
                    Label("Play \(StreamController.normalizedURL(newURL))", systemImage: "play.fill")
                }
                Button {
                    controller.add(url: StreamController.normalizedURL(newURL))
                    newURL = ""
                } label: {
                    Label("Save to list", systemImage: "bookmark")
                }
            }
        }
    }

    @ViewBuilder
    private var savedSection: some View {
        Section("Saved") {
            if controller.saved.isEmpty {
                Text("No saved streams yet. Add one above.").foregroundStyle(.secondary)
            }
            ForEach(controller.saved) { stream in
                Button {
                    open(stream.url, quickQuality)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stream.name)
                        Text(stream.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                // Press and hold on the remote.
                .contextMenu {
                    Button { open(stream.url, "best") } label: { Label("Play video", systemImage: "play.tv") }
                    Button { open(stream.url, "audio_only") } label: { Label("Play audio only", systemImage: "headphones") }
                    Button(role: .destructive) { controller.remove(stream) } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }

    /// Streams playing on other devices (a phone), to continue here.
    @ViewBuilder
    private var nearbySection: some View {
        let nearby = handoff.peers.filter { $0.url != nil }
        if !nearby.isEmpty {
            Section("Playing nearby") {
                ForEach(nearby) { peer in
                    Button {
                        Task { await handoff.take(from: peer) }
                    } label: {
                        HStack(spacing: 20) {
                            Image(systemName: peer.symbol)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(peer.title ?? StreamController.defaultName(for: peer.url ?? ""))
                                Text("On \(peer.name) · play here").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if handoff.busyPeer == peer.name { ProgressView() }
                        }
                    }
                    .disabled(handoff.busyPeer != nil)
                }
            }
        }
    }

    /// Open `url` at the quick quality (pushed from a phone); whether it plays.
    private func openHere(_ url: String) async -> Bool {
        await controller.open(url: url, quality: quickQuality)
        return controller.player.hasStream && controller.playingURL == url
    }

    private func playNew() {
        let url = StreamController.normalizedURL(newURL)
        guard !url.isEmpty else { return }
        open(url, quickQuality)
    }

    private func open(_ url: String, _ quality: String) {
        guard !controller.busy else { return }
        Task { await controller.open(url: url, quality: quality) }
    }

    // MARK: - Debug server

    #if DEBUG
    private static let debugActions = ["open {url, quality?}", "play {quality}", "stop", "retry",
                                       "setting {key, value}", "save {url, name?}", "unsave {url}",
                                       "chat {command: focus|exit|start|up|down|left|right|select|stop}"]
        + Handoff.debugActions

    private func registerDebugHooks() {
        DebugServer.shared.app = .init(state: debugState, perform: debugAction)
        // Every focus move, for following the remote on a real TV.
        NotificationCenter.default.addObserver(forName: UIFocusSystem.didUpdateNotification,
                                               object: nil, queue: .main) { note in
            let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext
            let name = { (item: UIFocusItem?) in item.map { String(describing: type(of: $0)) } ?? "nil" }
            debugTrace("focus \(name(context?.previouslyFocusedItem)) -> \(name(context?.nextFocusedItem)) " +
                       "heading=\(context?.focusHeading.rawValue ?? 0)")
        }
        if DebugServer.enabled { DebugServer.shared.start() }
    }

    private func debugState() -> [String: Any] {
        let p = controller.player
        return [
            "platform": "tvOS", "services": Services.current.name,
            "handoff": handoff.debugState(),
            "player_shown": showPlayer,
            "idle_timer_disabled": UIApplication.shared.isIdleTimerDisabled,
            "pixel_shift_px": UserDefaults.standard.bool(forKey: PixelShift.settingKey)
                ? PixelShift.pixels(at: Date()) as Any : NSNull(),
            "url": controller.urlText, "status": controller.status, "busy": controller.busy,
            "plugin": controller.pluginName as Any, "qualities": controller.qualities,
            "selected_quality": controller.selectedQuality,
            "chat_url": controller.chatURL?.absoluteString as Any,
            "chat_webview_url": DebugServer.shared.webViewURL as Any,
            "chat_remote": ["active": chatRemote.active, "current": chatRemote.current] as [String: Any],
            "focused": UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
                .flatMap { $0.focusSystem?.focusedItem }.map { String(describing: type(of: $0)) } as Any,
            "saved": controller.saved.map { ["name": $0.name, "url": $0.url] },
            "player": [
                "has_stream": p.hasStream, "audio_only": p.isAudioOnly, "reconnecting": p.isReconnecting,
                "failed": p.playbackFailed, "video_height": p.videoHeight as Any, "rate": p.player.rate,
                "time_control": ["paused", "waiting", "playing"][p.player.timeControlStatus.rawValue],
            ] as [String: Any],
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
        case "open": await controller.open(url: try arg("url"), quality: args["quality"] as? String ?? "best")
        case "play": await controller.play(quality: try arg("quality"))
        case "stop": controller.stop()
        case "retry": controller.player.retry()
        case "setting":
            let key = try arg("key")
            if let value = args["value"], !(value is NSNull) {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        case "chat":
            switch try arg("command") {
            // focus/exit go through the player screen's focus, like the remote.
            case "focus": chatRemote.requestFocus()
            case "exit": chatRemote.requestExit()
            case "start": chatRemote.begin()
            case "stop": chatRemote.end()
            case "select": chatRemote.select()
            case let dir:
                guard let d = ChatRemote.Direction(rawValue: dir) else { throw DebugServer.ActionError("bad command \(dir)") }
                chatRemote.move(d)
            }
        case "save": controller.add(url: try arg("url"), name: args["name"] as? String)
        case "unsave":
            let url = try arg("url")
            guard let stream = controller.saved.first(where: { $0.url == url }) else {
                throw DebugServer.ActionError("not saved: \(url)")
            }
            controller.remove(stream)
        default:
            throw DebugServer.ActionError("unknown action \"\(name)\"; one of: \(Self.debugActions.joined(separator: ", "))")
        }
    }
    #endif
}

struct TVSettingsView: View {
    @AppStorage("twitch_low_latency") private var lowLatency = false
    @AppStorage("auto_quality") private var autoQuality = false
    @AppStorage("audio_only_in_background") private var audioOnlyInBackground = false
    @AppStorage(PixelShift.settingKey) private var pixelShift = false
    @AppStorage("quick_quality") private var quickQuality = "best"
    @AppStorage("chat_betterttv") private var betterTTV = true
    @AppStorage(TVPlayerScreen.showChatKey) private var showChat = true
    @AppStorage(LegacyWebChat.scaleKey) private var chatScale = LegacyWebChat.defaultScale
    @AppStorage(LegacyWebChat.oledKey) private var oledChat = true
    @AppStorage(LegacyWebChat.minimalKey) private var minimalChat = false
    #if DEBUG
    @AppStorage(DebugServer.settingKey) private var debugServer = false
    #endif

    var body: some View {
        List {
            Section("Playback") {
                Picker("Open streams with", selection: $quickQuality) {
                    Text(autoQuality ? "Auto" : "Best").tag("best")
                    Text("Audio only").tag("audio_only")
                }
                Toggle("Twitch low latency", isOn: $lowLatency)
                Toggle("Auto quality (adapts to your connection)", isOn: $autoQuality)
                Toggle("Audio only in the background", isOn: $audioOnlyInBackground)
                Toggle("OLED pixel shift (moves the video 1 px at a time)", isOn: $pixelShift)
            }
            if Services.current.chat != nil {
                Section("Chat") {
                    Toggle("Show chat beside the video", isOn: $showChat)
                    Toggle("BetterTTV emotes", isOn: $betterTTV)
                    Picker("Chat size", selection: $chatScale) {
                        Text("1×").tag(1.0)
                        Text("1.25×").tag(1.25)
                        Text("1.5×").tag(1.5)
                    }
                    Toggle("OLED black background", isOn: $oledChat)
                    Toggle("Minimal chat (messages only)", isOn: $minimalChat)
                }
            }
            #if DEBUG
            Section("Developer") {
                Toggle("Debug server (port \(DebugServer.port.rawValue))", isOn: $debugServer)
                    .onChange(of: debugServer) { _, on in
                        if on {
                            DebugServer.shared.start()
                        } else if !DebugServer.launchEnabled {
                            DebugServer.shared.stop()
                        }
                    }
                if debugServer || DebugServer.launchEnabled, !DebugServer.loopbackOnly {
                    LabeledContent("Address",
                                   value: "http://\(DebugServer.addresses.first ?? "<device-ip>"):\(DebugServer.port.rawValue)")
                    LabeledContent("Token", value: DebugServer.token)
                }
            }
            #endif
            PairedDevicesSection()
            Section("About") {
                LabeledContent("Version", value: appVersion)
            }
        }
        .navigationTitle("Settings")
    }

    private var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }
}
