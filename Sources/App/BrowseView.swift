import SwiftUI

/// The main page: a Following tab (followed Twitch channels live now) and a
/// Saved tab (add a URL, open saved streams), with the quick quality in the
/// header for both. Opening a stream is delegated to the parent, which expands
/// the player.
struct BrowseView: View {
    @ObservedObject var controller: StreamController
    /// Open (url, quality) — parent resolves + plays and expands the player.
    var openStream: (String, String) -> Void
    var showDiagnostics: () -> Void

    enum Tab: String { case following, saved }

    /// Quick quality applied when tapping a stream or "Play".
    @AppStorage("quick_quality") private var quickQuality: String = "best"
    /// With Auto quality on, "best" opens the adaptive stream instead.
    @AppStorage("auto_quality") private var autoQuality = false
    @AppStorage("browse_tab") private var tab: Tab = .following
    @State private var newURL: String = ""

    private let quickOptions = ["best", "audio_only"]
    /// Builds that can't log in have no followed channels, so no Following tab.
    private let canFollow = Services.current.auth.canLogIn

    private var shownTab: Tab { canFollow ? tab : .saved }

    var body: some View {
        VStack(spacing: 0) {
            header
            if canFollow {
                Picker("Tab", selection: $tab) {
                    Text("Following").tag(Tab.following)
                    Text("Saved").tag(Tab.saved)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }
            if let message = statusBanner {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(controller.busy ? Color.secondary : Color.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 6)
            }
            List {
                switch shownTab {
                case .following: followingContent
                case .saved:
                    addSection
                    savedSection
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await controller.refreshFollowed() }
        }
        .task { await controller.refreshFollowed() }
        // An old failure doesn't belong to the other tab's streams.
        .onChange(of: tab) { _ in if !controller.busy { controller.status = "" } }
    }

    /// Progress and failures from opening a stream, shown above the list so a
    /// long list can't push them off screen. Success ("Playing …") isn't shown:
    /// the player says that.
    private var statusBanner: String? {
        let s = controller.status
        let failed = ["No streams", "Cannot play", "Error"].contains { s.hasPrefix($0) }
        return controller.busy || failed ? (s.isEmpty ? nil : s) : nil
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("Streamlink")
                .font(.largeTitle.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Picker("Quick quality", selection: $quickQuality) {
                Text(autoQuality ? "Auto" : "Best").tag("best")
                Text("Audio").tag("audio_only")
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Button {
                showDiagnostics()
            } label: {
                Image(systemName: "gearshape")
                    .font(.title2)
            }
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var addSection: some View {
        Section("Add a stream") {
            HStack(spacing: 8) {
                TextField("Twitch channel or URL", text: $newURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit(playNew)
                Button(action: playNew) {
                    if controller.busy { ProgressView() } else { Text("Play") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.busy || newURL.isEmpty)
            }

            if !newURL.isEmpty {
                Button {
                    controller.add(url: StreamController.normalizedURL(newURL))
                    newURL = ""
                } label: {
                    Label("Save to list", systemImage: "bookmark")
                }
            }
        }
    }

    /// Followed channels live now, or a prompt to log in.
    @ViewBuilder
    private var followingContent: some View {
        if let live = controller.followedLive {
            Section {
                // First, not in the footer, so a long list can't hide it.
                if let error = controller.followedError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                if live.isEmpty {
                    Text(controller.followedLoading ? "Loading…"
                         : controller.followedError == nil ? "No followed channels are live." : "Couldn't load followed channels.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(live) { channel in
                    Button {
                        openStream(channel.url, quickQuality)
                    } label: {
                        FollowedChannelRow(channel: channel)
                    }
                    .contextMenu {
                        ForEach(quickOptions, id: \.self) { q in
                            Button("Play \(label(for: q))") { openStream(channel.url, q) }
                        }
                        Button {
                            controller.add(url: channel.url, name: channel.displayName)
                        } label: {
                            Label("Save to list", systemImage: "bookmark")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Live now")
                    if controller.followedLoading { ProgressView().controlSize(.mini) }
                }
            }
        } else {
            Section {
                Text("Log in to Twitch to see the channels you follow that are live now.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    showDiagnostics()
                } label: {
                    Label("Log in in Settings", systemImage: "person.crop.circle.badge.plus")
                }
            }
        }
    }

    @ViewBuilder
    private var savedSection: some View {
        if controller.saved.isEmpty {
            Section("Saved") {
                Text("No saved streams yet. Add one above.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else {
            Section("Saved") {
                ForEach(controller.saved) { stream in
                    Button {
                        openStream(stream.url, quickQuality)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stream.name).foregroundStyle(.primary)
                            Text(stream.url)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            controller.remove(stream)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        ForEach(quickOptions, id: \.self) { q in
                            Button("Play \(label(for: q))") { openStream(stream.url, q) }
                        }
                        Button(role: .destructive) { controller.remove(stream) } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
                .onDelete { controller.remove(atOffsets: $0) }
            }
        }
    }

    private func playNew() {
        let url = StreamController.normalizedURL(newURL)
        guard !url.isEmpty else { return }
        openStream(url, quickQuality)
    }

    private func label(for quality: String) -> String {
        switch quality {
        case "best": return autoQuality ? "Auto" : "Best"
        case "audio_only": return "Audio"
        default: return quality
        }
    }
}

/// A live followed channel: avatar, name, viewers, stream title and game.
private struct FollowedChannelRow: View {
    let channel: TwitchFollows.Channel

    var body: some View {
        HStack(spacing: 10) {
            AsyncImage(url: channel.profileImageURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.secondary.opacity(0.2)
            }
            .frame(width: 36, height: 36)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(channel.displayName).foregroundStyle(.primary)
                    Spacer()
                    Label(channel.viewers.formatted(.number.notation(.compactName)), systemImage: "circle.fill")
                        .labelStyle(ViewerCountLabelStyle())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let title = channel.title, !title.isEmpty {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let game = channel.game {
                    Text(game)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A small red live dot before the viewer count.
private struct ViewerCountLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 6)).foregroundStyle(.red)
            configuration.title
        }
    }
}
