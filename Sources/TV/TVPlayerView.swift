import SwiftUI
import AVKit

/// Full-screen player: video, with the stream's chat in a column beside it
/// when this build has chat and the user wants it.
///
/// The chat takes focus (swipe right from the video, or "Interact with chat"
/// in the transport bar); then the remote drives its buttons through
/// `ChatRemote`, and Menu returns to the video.
struct TVPlayerScreen: View {
    static let showChatKey = "tv_show_chat"

    @ObservedObject var controller: StreamController
    @ObservedObject var remote: ChatRemote
    @AppStorage(showChatKey) private var showChat = true
    @AppStorage("chat_betterttv") private var betterTTV = true
    @AppStorage(LegacyWebChat.scaleKey) private var chatScale = LegacyWebChat.defaultScale
    @AppStorage(LegacyWebChat.oledKey) private var oled = true
    @FocusState private var chatFocused: Bool
    @AppStorage(PixelShift.settingKey) private var pixelShift = false
    @Environment(\.displayScale) private var displayScale
    /// Keeps the video unfocusable while in chat. Cleared before leaving, so
    /// focus has somewhere to go (else it stays in chat).
    @State private var videoLocked = false
    /// Briefly set when leaving chat: the focus target is removed, which is
    /// the only reliable way to hand focus back to the UIKit player.
    @State private var chatReleasing = false

    var body: some View {
        HStack(spacing: 0) {
            // Ticks once per pixel-shift step; static while the setting is off.
            TimelineView(.periodic(from: .now, by: pixelShift ? PixelShift.stepInterval : 3600)) { context in
                ZStack {
                    TVPlayerView(controller: controller, onInteractChat: remote.requestFocus)
                        // While in chat, the video can't take focus, so swipes stay in chat.
                        .disabled(videoLocked)
                    statusOverlay
                }
                // The video is letterboxed in this box, so it stays on screen.
                .offset(y: pixelShift ? CGFloat(PixelShift.pixels(at: context.date)) / displayScale : 0)
            }
            // On the video beside the chat, not over the chat's own content.
            .overlay(alignment: .topTrailing) { if chatFocused { chatHint } }
            if showChat, let url = controller.chatURL, let chat = Services.current.chat {
                chat.chatView(url: url, betterTTV: betterTTV)
                    .environment(\.chatRemote, remote)
                    .environment(\.chatInteracting, remote.active)
                    .overlay {
                        // The column itself shows that chat has focus.
                        if chatFocused { Rectangle().strokeBorder(.white.opacity(0.85), lineWidth: 6) }
                    }
                    .overlay { if !chatReleasing { chatFocusTarget } }
                    // 352 CSS px of chat (phone-width, which Twitch lays out fine), widened with the zoom.
                .frame(width: (352 * chatScale).rounded())
                .background(oled ? Color.black : Color(red: 0.055, green: 0.055, blue: 0.063))   // Twitch's dark grey
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
        .onChange(of: chatFocused) { _, focused in
            debugTrace("chatFocused \(focused)")
            videoLocked = focused
            if focused { remote.begin() } else { remote.end() }
        }
        .modifier(FocusRequests(remote: remote, focus: focusChat, exit: leaveChat))
        // Closed while in chat: onChange(of: chatFocused) may not fire.
        .onDisappear { remote.end() }
    }

    /// What takes focus for the chat: a clear button over the page (which a
    /// UIWebView can't take itself). The remote's arrows and Select drive the
    /// page through `ChatRemote`; Menu leaves.
    private var chatFocusTarget: some View {
        Button { remote.select() } label: {
            Color.clear.contentShape(Rectangle())
        }
        .buttonStyle(PlainLabelButtonStyle())
        .focused($chatFocused)
        .onMoveCommand { direction in
            debugTrace("chat move \(direction)")
            switch direction {
            case .up: remote.move(.up)
            case .down: remote.move(.down)
            case .left: remote.move(.left)
            case .right: remote.move(.right)
            @unknown default: break
            }
        }
        .onExitCommand { debugTrace("chat exit command"); leaveChat() }
    }

    private var chatHint: some View {
        VStack(spacing: 4) {
            if !remote.current.isEmpty {
                Text(remote.current).font(.caption.bold()).lineLimit(1)
            }
            Text("Arrows move · Select clicks · Menu returns to video")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
        .padding(.top, 60).padding(.trailing, 40)   // inside the TV-safe area (overscan)
        .allowsHitTesting(false)
    }

    private func focusChat() {
        // After the transport bar's menu has closed, or it takes focus back.
        debugTrace("focus chat requested")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            chatFocused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { debugTrace("after focus request: chatFocused=\(chatFocused)") }
        }
    }

    private func leaveChat() {
        videoLocked = false
        chatReleasing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { chatReleasing = false }
    }

    /// The chat column's focus requests ("Interact with chat", debug server).
    private struct FocusRequests: ViewModifier {
        @ObservedObject var remote: ChatRemote
        let focus: () -> Void
        let exit: () -> Void

        func body(content: Content) -> some View {
            content
                .onChange(of: remote.focusRequest) { _, _ in focus() }
                .onChange(of: remote.exitRequest) { _, _ in exit() }
        }
    }

    @ViewBuilder
    private var statusOverlay: some View {
        let player = controller.player
        if player.playbackFailed {
            ZStack {
                Color.black.opacity(0.7)
                VStack(spacing: 24) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 60)).foregroundStyle(.yellow)
                    Text("Playback failed").font(.headline)
                    Button { player.retry() } label: { Label("Retry", systemImage: "arrow.clockwise") }
                }
            }
        } else if player.isReconnecting {
            VStack(spacing: 16) {
                ProgressView()
                Text("Reconnecting…").font(.callout)
            }
            .padding(32)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
            .allowsHitTesting(false)
        }
    }
}

/// Just the label: no tvOS focus lift/scale, since the chat page outlines
/// its own current button.
private struct PlainLabelButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// `AVPlayerViewController` on the shared player, with a Quality menu (and a
/// chat toggle) in its transport bar.
struct TVPlayerView: UIViewControllerRepresentable {
    @ObservedObject var controller: StreamController
    var onInteractChat: () -> Void
    @AppStorage(TVPlayerScreen.showChatKey) private var showChat = true

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = controller.player.player
        vc.allowsPictureInPicturePlayback = true
        vc.delegate = context.coordinator
        context.coordinator.controller = vc
        context.coordinator.model = controller.player
        context.coordinator.observeAppLifecycle()
        controller.player.player.play()
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        // Rebuild only on change, so an open menu isn't replaced under the user.
        let chatAvailable = Services.current.chat != nil && controller.chatURL != nil
        let key = [controller.qualities.joined(separator: ","), controller.selectedQuality,
                   "\(controller.busy)", "\(chatAvailable && showChat)", "\(chatAvailable)"].joined(separator: "|")
        guard context.coordinator.menuKey != key else { return }
        context.coordinator.menuKey = key

        var items: [UIMenuElement] = []
        if !controller.qualities.isEmpty {
            let qualities = controller.qualities.map { quality in
                UIAction(title: controller.displayName(for: quality),
                         attributes: controller.busy ? .disabled : [],
                         state: quality == controller.selectedQuality ? .on : .off) { [controller] _ in
                    Task { await controller.play(quality: quality) }
                }
            }
            items.append(UIMenu(title: "Quality", image: UIImage(systemName: "slider.horizontal.3"),
                                options: .singleSelection, children: qualities))
        }
        if chatAvailable {
            items.append(UIAction(title: "Chat", image: UIImage(systemName: "bubble.left.and.bubble.right"),
                                  state: showChat ? .on : .off) { _ in
                UserDefaults.standard.set(!showChat, forKey: TVPlayerScreen.showChatKey)
            })
            if showChat {
                items.append(UIAction(title: "Interact with chat",
                                      image: UIImage(systemName: "hand.point.up.left")) { [onInteractChat] _ in
                    onInteractChat()
                })
            }
        }
        vc.transportBarCustomMenuItems = items
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: Coordinator) {
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Keeps audio playing when the app leaves the foreground (Home, another
    /// app, the TV's screen saver): AVKit pauses a player that's still attached
    /// to a hidden AVPlayerViewController, so detach it unless PiP is showing it,
    /// and reattach on return. As on iOS (see PlayerView), adaptive streams then
    /// drop to their audio-only variant.
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var menuKey: String?
        weak var controller: AVPlayerViewController?
        var model: PlayerModel?
        private var pipActive = false
        /// Whether it was playing as the app left the foreground.
        private var wasPlaying = false
        /// When playback last stopped. AVKit pauses the attached player as the
        /// app resigns active, before willResignActive is delivered, so a stop
        /// just before it was the system's, not the user's.
        private var stoppedAt = Date.distantPast
        private var rateObservation: NSKeyValueObservation?

        /// Keep the screensaver away while video plays. AVKit only does this
        /// for its own full-screen presentation, not an embedded player like
        /// ours. Audio-only lets it run, as the Music app does.
        func updateIdleTimer() {
            guard let model else { return }
            let watching = model.player.rate > 0 && !model.isAudioOnly
            if UIApplication.shared.isIdleTimerDisabled != watching {
                UIApplication.shared.isIdleTimerDisabled = watching
                trace("screensaver \(watching ? "blocked" : "allowed")")
            }
        }

        func observeAppLifecycle() {
            rateObservation = model?.player.observe(\.rate, options: [.old, .new]) { [weak self] _, change in
                let was = (change.oldValue ?? 0) > 0, now = (change.newValue ?? 0) > 0
                DispatchQueue.main.async {
                    if was, !now { self?.stoppedAt = Date() }
                    self?.trace("rate \(change.newValue ?? 0)")
                    self?.updateIdleTimer()
                }
            }
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(willResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
            nc.addObserver(self, selector: #selector(didBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
            nc.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
            nc.addObserver(self, selector: #selector(willEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func willResignActive() {
            // The KVO hop above may not have landed yet; let it run first.
            DispatchQueue.main.async { [weak self] in
                guard let self, let model else { return }
                wasPlaying = model.player.rate > 0 || Date().timeIntervalSince(stoppedAt) < 1
                trace("resign active, playing=\(wasPlaying)")
            }
        }

        private func trace(_ message: String) {
            #if DEBUG
            let line = String(format: "%.3f player %@", Date().timeIntervalSince1970, message)
            Task { @MainActor in DebugServer.shared.append(line) }
            #endif
        }

        /// Back from an interruption that didn't background the app (the
        /// screensaver, Control Center): AVKit paused it on the way out.
        @objc private func didBecomeActive() {
            trace("became active, wasPlaying=\(wasPlaying) rate=\(model?.player.rate ?? -1)")
            if wasPlaying, let model, model.player.rate == 0 { model.resumeAfterSystemPause() }
            wasPlaying = false
            updateIdleTimer()
        }

        @objc private func didEnterBackground() {
            trace("background, rate=\(model?.player.rate ?? -1) pip=\(pipActive) attached=\(controller?.player != nil)")
            guard !pipActive, let controller, controller.player != nil, let model else { return }
            controller.player = nil
            model.setBackgroundAudioOnly(true)
            if wasPlaying { model.resumeAfterSystemPause() }
        }

        @objc private func willEnterForeground() {
            trace("foreground, rate=\(model?.player.rate ?? -1)")
            model?.setBackgroundAudioOnly(false)
            guard !pipActive, let controller, let model else { return }
            if controller.player == nil { controller.player = model.player }
            // Also covers a background stint where the system kept it paused.
            if wasPlaying, model.player.rate == 0 { model.resumeAfterSystemPause() }
            wasPlaying = false
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            pipActive = true
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            pipActive = false
        }
    }
}
