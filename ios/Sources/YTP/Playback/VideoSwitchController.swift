#if os(iOS)
import AVFoundation
import Foundation
import Observation
import SwiftUI
import UIKit
import YTPCore
import YTPYouTube

/// Manages the Audio ↔ Video toggle for YouTube tracks using a dedicated muted `AVPlayer` synced to the main
/// `PlayerEngine`. Audio continues uninterrupted through the main engine (EQ, loudness normalization, background
/// audio session, and AirPlay remain untouched).
@MainActor
@Observable
final class VideoSwitchController {
    enum State: Equatable {
        case off
        case loading
        case ready
        case unavailable(String)
    }

    private(set) var isVideoMode = false
    private(set) var state: State = .off
    private(set) var currentVideoId: String?
    /// Toggle between `.resizeAspect` (letterboxed, false) and `.resizeAspectFill` (cropped to fill, true).
    var aspectFill = false

    @ObservationIgnored let player: AVPlayer
    @ObservationIgnored private let httpProvider: @MainActor () -> any HTTPTransport
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var cache: [String: ResolvedVideo] = [:]
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var lastTargetPosition: Double = 0
    @ObservationIgnored private var lastIsPlaying = false
    @ObservationIgnored private var lastPlaybackRate: Float = 1.0
    @ObservationIgnored private var foreground = true

    private static let syncDriftThreshold: Double = 0.35

    private struct ResolvedVideo: Sendable {
        let url: URL
        let headers: [String: String]
        let expiresAt: Date
    }

    init(http: (any HTTPTransport)? = nil) {
        let p = AVPlayer()
        p.isMuted = true
        p.volume = 0
        p.allowsExternalPlayback = false
        p.automaticallyWaitsToMinimizeStalling = true
        p.preventsDisplaySleepDuringVideoPlayback = true
        self.player = p
        self.httpProvider = { http ?? AppEnvironment.shared.http }
    }

    /// True when the track has a YouTube video ID capable of video playback.
    func canShowVideo(for track: Track?) -> Bool {
        guard let id = track?.videoId else { return false }
        return MediaID.isYouTubeId(id)
    }

    /// Toggles video mode on or off for the current track.
    func toggle(videoId: String?, position: Double, isPlaying: Bool, playbackRate: Double = 1.0) {
        if isVideoMode {
            disable()
        } else if let videoId, MediaID.isYouTubeId(videoId) {
            enable(videoId: videoId, position: position, isPlaying: isPlaying, playbackRate: playbackRate)
        } else {
            state = .unavailable("Video is only available for YouTube tracks")
        }
    }

    /// Enables video mode for `videoId` and syncs to the given playback position and state.
    func enable(videoId: String, position: Double, isPlaying: Bool, playbackRate: Double = 1.0) {
        guard MediaID.isYouTubeId(videoId) else {
            isVideoMode = false
            state = .unavailable("Video is only available for YouTube tracks")
            return
        }
        isVideoMode = true
        lastTargetPosition = max(0, position)
        lastIsPlaying = isPlaying
        lastPlaybackRate = Float(min(2.0, max(0.5, playbackRate)))

        if currentVideoId == videoId, state == .ready, player.currentItem != nil {
            applySync(position: lastTargetPosition, isPlaying: lastIsPlaying, rate: lastPlaybackRate, forceSeek: true)
            return
        }
        loadVideo(videoId: videoId)
    }

    /// Disables video mode, pauses and clears the muted video player without affecting audio.
    func disable() {
        resolveTask?.cancel()
        resolveTask = nil
        isVideoMode = false
        state = .off
        currentVideoId = nil
        seeking = false
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    /// Keeps the muted video player synced within `0.35 s` of the main `PlayerEngine`'s position, play state, and speed.
    func sync(videoId: String?, position: Double, isPlaying: Bool, playbackRate: Double = 1.0) {
        guard isVideoMode else { return }
        lastTargetPosition = max(0, position)
        lastIsPlaying = isPlaying
        lastPlaybackRate = Float(min(2.0, max(0.5, playbackRate)))

        guard let videoId, MediaID.isYouTubeId(videoId) else {
            resolveTask?.cancel()
            resolveTask = nil
            currentVideoId = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            state = .unavailable("No video for this track")
            return
        }

        if videoId != currentVideoId {
            loadVideo(videoId: videoId)
            return
        }

        guard foreground, state == .ready else {
            if !foreground { player.pause() }
            return
        }
        applySync(position: lastTargetPosition, isPlaying: lastIsPlaying, rate: lastPlaybackRate, forceSeek: false)
    }

    /// Pauses muted video decoding in the background to conserve battery, then re-syncs when foregrounded.
    func setForeground(_ isForeground: Bool) {
        foreground = isForeground
        guard isVideoMode else { return }
        if !isForeground {
            player.pause()
        } else if state == .ready {
            applySync(position: lastTargetPosition, isPlaying: lastIsPlaying, rate: lastPlaybackRate, forceSeek: true)
        }
    }

    // MARK: - Loading & Sync

    private func loadVideo(videoId: String) {
        resolveTask?.cancel()
        currentVideoId = videoId
        state = .loading
        seeking = false
        player.pause()
        player.replaceCurrentItem(with: nil)

        let http = httpProvider()
        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resolved = try await self.resolveVideo(videoId: videoId, http: http)
                guard !Task.isCancelled, self.isVideoMode, self.currentVideoId == videoId else { return }
                self.attach(resolved)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.isVideoMode, self.currentVideoId == videoId else { return }
                self.state = .unavailable("Video unavailable")
            }
        }
    }

    private func attach(_ resolved: ResolvedVideo) {
        var options: [String: Any] = [:]
        if !resolved.headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = resolved.headers
        }
        let asset = AVURLAsset(url: resolved.url, options: options.isEmpty ? nil : options)
        let item = AVPlayerItem(asset: asset)
        player.isMuted = true
        player.volume = 0
        player.replaceCurrentItem(with: item)
        state = .ready
        if foreground {
            applySync(position: lastTargetPosition, isPlaying: lastIsPlaying, rate: lastPlaybackRate, forceSeek: true)
        }
    }

    private func applySync(position: Double, isPlaying: Bool, rate: Float, forceSeek: Bool) {
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            state = .unavailable("Video playback failed")
            player.pause()
            return
        }

        let isLive = item.duration.isIndefinite
        let currentSeconds = item.currentTime().seconds
        let drift = currentSeconds.isFinite ? abs(currentSeconds - position) : .infinity

        if !isLive, (forceSeek || drift > Self.syncDriftThreshold), !seeking {
            seeking = true
            let target = CMTime(seconds: max(0, position), preferredTimescale: 600)
            let tolerance = CMTime(seconds: 0.15, preferredTimescale: 600)
            item.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.seeking = false
                        if self.isVideoMode, self.foreground, self.state == .ready {
                            self.applyPlayState(isPlaying: self.lastIsPlaying, rate: self.lastPlaybackRate)
                        }
                    }
                }
            }
        }

        applyPlayState(isPlaying: isPlaying, rate: rate)
    }

    private func applyPlayState(isPlaying: Bool, rate: Float) {
        player.isMuted = true
        player.volume = 0
        if isPlaying && foreground {
            player.defaultRate = rate
            if abs(player.rate - rate) > 0.01 {
                player.rate = rate
            }
        } else {
            if player.rate != 0 {
                player.pause()
            }
        }
    }

    // MARK: - Video URL Resolution

    private func resolveVideo(videoId: String, http: any HTTPTransport) async throws -> ResolvedVideo {
        let now = Date()
        if let hit = cache[videoId], hit.expiresAt > now {
            return hit
        }

        // 1. Prefer bundled yt-dlp when available (handles the widest set of YouTube formats).
        if YtDlpEngine.isBundled {
            if let hit = await resolveViaYtDlp(videoId: videoId, now: now) {
                cache[videoId] = hit
                return hit
            }
        }

        // 2. Fallback to InnerTube /player ladder for muxed MP4 (itag 22/18), H.264 MP4 adaptive, or HLS.
        if let hit = try await resolveViaInnerTube(videoId: videoId, http: http, now: now) {
            cache[videoId] = hit
            return hit
        }

        throw YTPError.unavailable("No playable video stream found")
    }

    private func resolveViaYtDlp(videoId: String, now: Date) async -> ResolvedVideo? {
        let format = "22/18/best[ext=mp4][height<=720]/bestvideo[ext=mp4][vcodec^=avc1][height<=720]/best[ext=mp4]"
        guard let v = try? await YtDlpEngine.shared.resolve(videoId: videoId, format: format, fresh: false),
              v["ok"]?.boolValue == true,
              let urlStr = v["url"]?.stringValue,
              let url = URL(string: urlStr) else {
            return nil
        }
        var headers: [String: String] = [:]
        for (k, value) in v["headers"]?.objectValue ?? [:] {
            if let str = value.stringValue { headers[k] = str }
        }
        return ResolvedVideo(url: url, headers: headers, expiresAt: InnerTubeStreamResolver.expiry(of: url, now: now))
    }

    private func resolveViaInnerTube(videoId: String, http: any HTTPTransport, now: Date) async throws -> ResolvedVideo? {
        let visitor = AppEnvironment.shared.store.settings.string(InnerTubeStreamResolver.visitorKey)
        let clients = PlayerClient.ladder + [.ios]
        for client in clients {
            try Task.checkCancellation()
            guard let request = client.playerRequest(videoId: videoId, visitorData: visitor) else { continue }
            guard let resp = try? await http.send(request), resp.isSuccess,
                  let v = try? JSONValue.parse(resp.body) else { continue }
            guard case .ok = PlayabilityClassifier.classify(v) else { continue }

            if let picked = Self.pickVideoURL(from: v) {
                return ResolvedVideo(
                    url: picked,
                    headers: client.cdnHeaders,
                    expiresAt: InnerTubeStreamResolver.expiry(of: picked, now: now)
                )
            }
        }
        return nil
    }

    /// Selects a playable video URL from an InnerTube `/player` response:
    /// prefers muxed MP4 itag 22 (720p) > itag 18 (360p) > other muxed MP4 > H.264 adaptive MP4 <= 720p > HLS manifest.
    private static func pickVideoURL(from response: JSONValue) -> URL? {
        let muxed = (response.at("streamingData", "formats")?.arrayValue ?? []).compactMap(StreamFormat.init(json:))
            .filter { $0.url != nil }

        if let f22 = muxed.first(where: { $0.itag == 22 }), let s = f22.url, let u = URL(string: s) { return u }
        if let f18 = muxed.first(where: { $0.itag == 18 }), let s = f18.url, let u = URL(string: s) { return u }
        if let mp4 = muxed.first(where: { $0.mimeType.hasPrefix("video/mp4") }), let s = mp4.url, let u = URL(string: s) { return u }

        // Since our video layer is muted, H.264 video-only MP4 adaptive formats (136=720p, 135=480p, 134=360p)
        // play natively in AVPlayer with hardware decoding.
        let adaptive = (response.at("streamingData", "adaptiveFormats")?.arrayValue ?? []).compactMap(StreamFormat.init(json:))
            .filter { $0.url != nil && $0.mimeType.hasPrefix("video/mp4") && $0.mimeType.contains("avc1") }
        for preferredItag in [136, 135, 134, 133] {
            if let f = adaptive.first(where: { $0.itag == preferredItag }), let s = f.url, let u = URL(string: s) {
                return u
            }
        }
        if let anyH264 = adaptive.first, let s = anyH264.url, let u = URL(string: s) { return u }

        if let hls = response.at("streamingData", "hlsManifestUrl")?.stringValue, let u = URL(string: hls) {
            return u
        }
        return nil
    }
}

// MARK: - VideoPlayerSurface

/// SwiftUI surface wrapping an `AVPlayerLayer` with toggleable `.resizeAspect` / `.resizeAspectFill` gravity.
struct VideoPlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    var aspectFill: Bool = false

    init(player: AVPlayer, aspectFill: Bool = false) {
        self.player = player
        self.aspectFill = aspectFill
    }

    init(controller: VideoSwitchController) {
        self.player = controller.player
        self.aspectFill = controller.aspectFill
    }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        let targetGravity: AVLayerVideoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
        if uiView.playerLayer.videoGravity != targetGravity {
            uiView.playerLayer.videoGravity = targetGravity
        }
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
#endif
