import AVFoundation
import MediaPlayer
import UIKit

/// Headless smoke test, shared by the iOS and tvOS apps: launch with
/// `--smoke-url <URL>` to auto-resolve and play, and write the JSON result to
/// the app container's Documents for `xcrun simctl` / `devicectl` to read.
@MainActor
enum SmokeTest {
    static func runIfRequested(controller: StreamController) async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--smoke-url"), i + 1 < args.count else { return }
        let url = args[i + 1]
        let quality = args.firstIndex(of: "--smoke-quality").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "best"
        var out: [String: Any] = ["url": url, "quality": quality]
        out["platform"] = UIDevice.current.userInterfaceIdiom == .tv ? "tvOS" : "iOS"
        out["services"] = Services.current.name
        out["muted"] = PlayerModel.launchMuted
        out["chat_available"] = Services.current.chat != nil
        out["normalized_samples"] = Dictionary(["xqc", " twitch.tv/xqc ", url]
            .map { ($0, StreamController.normalizedURL($0)) }, uniquingKeysWith: { a, _ in a })
        do {
            let auth = await Services.current.auth.token()
            let r = try await ResolvedStreams.resolve(url, twitchAuth: auth)
            let sel = r.select(quality)
            out["ok"] = sel != nil
            out["plugin"] = r.plugin
            out["aliases"] = r.aliases
            out["streams"] = r.streams.map(\.name)
            out["request_headers"] = r.headers
            out["selected_url"] = sel?.url as Any
            out["selected_name"] = sel?.name as Any
            out["twitch_logged_in"] = auth != nil
            // Ad markers in a media playlist of this session (e.g. a pre-roll).
            let media = r.multivariant != nil ? r.streams.first?.url : nil
            if let media { out["playlist_markers"] = await playlistMarkers(media, headers: r.headers) }
            if let sel {
                controller.urlText = url
                // Populate qualities so the on-screen UI matches a real session.
                controller.qualities = r.qualityNames(allowAuto: UserDefaults.standard.bool(forKey: "auto_quality"))
                controller.aliasTargets = r.aliases
                controller.pluginName = r.plugin
                controller.selectedQuality = sel.name
                let lowLatency = args.contains("--smoke-low-latency")
                out["low_latency"] = lowLatency
                controller.player.load(sel, title: controller.nowPlayingTitle,
                                       subtitle: controller.pluginName ?? "Streamlink",
                                       adaptive: sel.name == "auto", lowLatency: lowLatency)
                controller.playingURL = url
                controller.refreshNowPlayingInfo(url: url, fallbackTitle: controller.nowPlayingTitle)
                controller.startWatchReporter(url: url)
                let pb = await probePlayback(sel)
                out.merge(pb) { _, new in new }
                out["qualities"] = controller.qualities
                out["video_height"] = controller.player.videoHeight as Any
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                out["video_height_10s"] = controller.player.videoHeight as Any
                // The shared player's own state, as the on-screen player sees it.
                out["player_time_control"] = ["paused", "waiting", "playing"][controller.player.player.timeControlStatus.rawValue]
                if let media { out["playlist_markers_10s"] = await playlistMarkers(media, headers: r.headers) }
                // Live streams only; nil for VOD.
                out["latency_10s"] = controller.player.latency as Any
                out["recommended_live_offset_10s"] = controller.player.player.currentItem
                    .map { $0.recommendedTimeOffsetFromLive.seconds }.flatMap { $0.isFinite ? $0 : nil } as Any
                if let ev = controller.player.player.currentItem?.accessLog()?.events.last {
                    out["observed_kbps"] = Int(ev.observedBitrate / 1000)
                    out["indicated_kbps"] = Int(ev.indicatedBitrate / 1000)
                    out["switch_bitrate_kbps"] = Int(ev.switchBitrate / 1000)
                    out["stalls"] = ev.numberOfStalls
                }
                out["label"] = controller.displayName(for: controller.selectedQuality)
                // Opt-in Twitch watch events. Turn them on for a run with
                // `-twitch_watch_events YES` and a Twitch URL; logged in and
                // with `--watch-interval 5`, `sent` > 0 proves Twitch accepted
                // one (HTTP 204). Otherwise the status shows why none was sent.
                out["watch_events"] = controller.watchReporter.debugState
                #if DEBUG
                // Advertised to other devices for handoff: the stream playing.
                out["handoff"] = Handoff.shared.debugState()
                #endif
                #if DEBUG
                // The chat page's OLED style (with --debug-server, which hands
                // the smoke test the chat web view).
                out["chat_style"] = await DebugServer.shared.evaluateInChat("""
                    return { oled: !!document.getElementById('__oled'),
                             minimal_hidden: document.querySelectorAll('[data-tvmin]').length,
                             theme_dark: document.documentElement.classList.contains('tw-root--theme-dark'),
                             body_background: getComputedStyle(document.body).backgroundColor }
                    """) ?? NSNull()
                #endif
                let np = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                out["now_playing_title"] = np[MPMediaItemPropertyTitle] as Any
                out["now_playing_artist"] = np[MPMediaItemPropertyArtist] as Any
                out["now_playing_artwork"] = (np[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
                    .map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" } as Any
            }
        } catch {
            out["ok"] = false
            out["error"] = error.localizedDescription
        }
        // Followed live channels as the Browse page shows them: null when not
        // logged in (no section); sample data with `--mock-followed`.
        await controller.refreshFollowed()
        out["followed_live"] = controller.followedLive.map {
            $0.map { ["login": $0.login, "viewers": $0.viewers, "game": $0.game as Any] }
        } as Any
        out["followed_error"] = controller.followedError as Any
        writeResult("smoke_result.json", out)
    }

    /// Segment titles, `EXT-X-DATERANGE` classes and discontinuities in a media
    /// playlist: Twitch marks ad breaks with `twitch-stitched-ad` ranges and
    /// non-"live" segment titles.
    private static func playlistMarkers(_ url: URL, headers: [String: String]) async -> [String: Any] {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: data, encoding: .utf8) else { return ["error": "fetch failed"] }
        let lines = text.components(separatedBy: .newlines)
        let titles = lines.filter { $0.hasPrefix("#EXTINF:") }
            .map { $0.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "" }
        let ranges = lines.filter { $0.hasPrefix("#EXT-X-DATERANGE:") }
        return [
            "titles": Array(Set(titles)).sorted(),
            "daterange_classes": Array(Set(ranges.compactMap { HLSPlaylistLoader.attribute("CLASS", in: $0) })).sorted(),
            "stitched_ad": ranges.contains { $0.contains("stitched-ad") } || titles.contains { $0.contains("Amazon") },
            "discontinuities": lines.filter { $0.hasPrefix("#EXT-X-DISCONTINUITY") }.count,
        ]
    }

    /// Build an AVPlayer exactly as PlayerView does and wait until it is actually
    /// playing (or fails), proving the native playback path end-to-end.
    private static func probePlayback(_ stream: SelectedStream) async -> [String: Any] {
        guard let url = URL(string: stream.url) else {
            return ["playback_ok": false, "playback_reason": "invalid url"]
        }
        var options: [String: Any] = [:]
        if !stream.headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = stream.headers }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        let probe = AVPlayer(playerItem: item)
        probe.isMuted = PlayerModel.launchMuted
        probe.play()
        for _ in 0..<40 {
            if item.status == .failed {
                return ["playback_ok": false,
                        "playback_reason": item.error?.localizedDescription ?? "item failed"]
            }
            if item.status == .readyToPlay, probe.timeControlStatus == .playing {
                // Stop it, so it doesn't compete with the real player measured next.
                probe.pause()
                probe.replaceCurrentItem(with: nil)
                return ["playback_ok": true, "time_control": "playing"]
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return ["playback_ok": false,
                "playback_reason": "timeout (itemStatus=\(item.status.rawValue) tcs=\(probe.timeControlStatus.rawValue))",
                "player_error": item.error?.localizedDescription as Any]
    }

    /// Into Documents, or Caches where Documents isn't writable (a tvOS device).
    private static func writeResult(_ name: String, _ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) else { return }
        for dir in [FileManager.SearchPathDirectory.documentDirectory, .cachesDirectory] {
            guard let url = FileManager.default.urls(for: dir, in: .userDomainMask).first else { continue }
            let file = url.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try data.write(to: file)
                NSLog("[Streamlink] RESULT_WRITTEN \(file.path)")
                return
            } catch {
                NSLog("[Streamlink] can't write \(file.path): \(error.localizedDescription)")
            }
        }
    }
}
