#if os(iOS)
import Foundation
import MediaPlayer
import UIKit
import YTPCore

/// `MPNowPlayingInfoCenter` (spec-playback 1.10): pushed on track selection, play/pause, seeks and duration changes,
/// never every tick (iOS extrapolates from elapsed + rate). Elapsed time is the seek target while seeking, clamped to
/// `[0, duration]`. Artwork loads asynchronously; the old artwork stays until the new one arrives (none for a new
/// track without a thumbnail). Shared by the lock screen, Control Center and CarPlay. The info is never cleared: a
/// paused or finished YTP keeps its last song (rate 0), so iOS keeps routing the play button to YTP.
@MainActor
final class NowPlayingCenter {
    private struct Pushed: Equatable {
        var uid: String?
        var playing: Bool
        /// Audio actually flowing. A load or stall ending is pushed too, so the elapsed time the lock screen
        /// extrapolates from is reset to the real spot once audio flows again.
        var rolling: Bool
        var duration: Int
        var isLive: Bool
        var index: Int
        var count: Int
    }

    private var last: Pushed?
    private var artwork: MPMediaItemArtwork?
    private var artworkFor: String?
    private var artworkTask: Task<Void, Never>?
    /// The thumbnail being loaded right now, so repeated updates for the same song don't restart the load.
    private var artworkLoading: String?
    private let widgetPublisher = WidgetStatePublisher()
    var artworkURL: @Sendable (String?) async -> URL? = { _ in nil }
    /// Instant cached / overridden cover URL, when already known (avoids flashing the thumbnail).
    var cachedArtworkURL: @Sendable (Track) async -> URL? = { _ in nil }
    /// The album cover from the Artwork sources (nil = keep the thumbnail), and a warm-up for the next song.
    var betterArtworkURL: @Sendable (Track) async -> URL? = { _ in nil }
    var prefetchArtwork: (Track) -> Void = { _ in }

    /// Clears cached artwork state so the next `update` immediately reloads the current track's cover
    /// (e.g. after a manual artwork override or reset).
    func invalidateArtwork() {
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkFor = nil
        artworkLoading = nil
        widgetPublisher.invalidateArtwork()
    }

    private static func artworkKey(for track: Track) -> String {
        "\(track.videoId)|\(track.thumbnail ?? "")"
    }

    /// Pushes when something the lock screen shows changed, or `force` (after a seek).
    func update(track: Track?, snapshot: PlayerSnapshot, queue: Queue, force: Bool = false) {
        let center = MPNowPlayingInfoCenter.default()
        guard let track else {
            // Never cleared (queue emptied, stopped): the last song stays with rate 0. Clearing it hands the
            // headphone / car play button to the previous Now Playing app (Pocket Casts) instead of YTP.
            if let l = last, l.playing || l.rolling {
                last?.playing = false
                last?.rolling = false
                var info = center.nowPlayingInfo ?? [:]
                info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
                center.nowPlayingInfo = info
                center.playbackState = .paused
                Self.trace("publish (queue empty) · keeps \"\(info[MPMediaItemPropertyTitle] as? String ?? "-")\" · rate 0 · state paused")
            }
            widgetPublisher.publish(track: nil, snapshot: snapshot, queue: queue)
            return
        }
        // Artwork follows the song's id + thumbnail, not the queue-item uid: at a gapless boundary the uid changes
        // before the queue reports the new track (the uid-keyed reload then fetched the OLD song's cover and never
        // retried, so the lock screen kept the previous artwork under the new title). Checked before the guard.
        let artKey = Self.artworkKey(for: track)
        if artKey != artworkFor, artKey != artworkLoading {
            artwork = nil
            artworkFor = nil
            loadArtwork(track, key: artKey)
        }
        if queue.items.indices.contains(queue.index + 1) { prefetchArtwork(queue.items[queue.index + 1].track) }
        let duration = snapshot.duration > 0 ? snapshot.duration : Double(track.duration ?? 0)
        let state = Pushed(uid: snapshot.currentUID, playing: snapshot.playing, rolling: snapshot.playing && !snapshot.buffering,
                           duration: Int(duration.rounded()),
                           isLive: snapshot.isLive, index: queue.index, count: queue.items.count)
        widgetPublisher.publish(track: track, snapshot: snapshot, queue: queue)
        guard force || state != last else { return }
        last = state
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album ?? "",
            // The play intent, not "audio this instant": a buffering gap, a track boundary or a reload at the same
            // spot must not flip the lock screen / CarPlay to paused (rate 0 reads as paused there).
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: queue.index,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queue.items.count,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: snapshot.isLive,
        ]
        if !snapshot.isLive {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = min(max(0, snapshot.position), max(duration, 0))
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        center.nowPlayingInfo = info
        center.playbackState = snapshot.playing ? .playing : .paused
        Self.trace("publish \"\(track.title)\" · \(track.artist) · art \(artwork != nil ? "yes" : "no")"
            + " · rate \(snapshot.playing ? 1 : 0) · state \(snapshot.playing ? "playing" : "paused")"
            + " · \(snapshot.isLive ? "live" : "\(Int(snapshot.position))/\(Int(duration)) s") · \(queue.index + 1)/\(queue.items.count)"
            + (force ? " · forced" : ""))
    }

    /// One line per Now Playing publish in the playback diagnostics log (Settings → playback diagnostics), so a
    /// device log shows what the lock screen / car was given.
    private static func trace(_ text: String) {
        PlaybackTrace.record("nowplaying", text)
    }

    /// MediaPlayer calls the request handler on its own queue (`_onQueue_pushNowPlayingInfoAndRetry`). A closure
    /// written inside this @MainActor class would be inferred main-actor isolated, and Swift 6 traps
    /// (`_dispatch_assert_queue_fail`) the moment it is called off the main thread: the handler is made here, in a
    /// nonisolated context, so it is a plain closure that only returns the image.
    nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: CGSize(width: 544, height: 544)) { @Sendable _ in image }
    }

    private func loadArtwork(_ track: Track, key: String) {
        artworkTask?.cancel()
        artworkLoading = key
        let thumb = track.thumbnail
        let resolve = artworkURL
        let cached = cachedArtworkURL
        let better = betterArtworkURL
        artworkTask = Task.detached(priority: .utility) { [weak self] in
            // Instant override or already-cached album cover: apply directly without flashing the thumbnail.
            if let url = await cached(track), let cover = await ImageCache.shared.image(for: url), !Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self, self.artworkLoading == key else { return }
                    self.apply(cover, for: track, key: key, source: "cover")
                    self.artworkLoading = nil
                }
                return
            }
            guard !Task.isCancelled else { return }
            // The thumbnail first (instant), then the looked-up album cover replaces it without ever delaying audio.
            if let thumb, let url = await resolve(thumb), let image = await ImageCache.shared.image(for: url), !Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self, self.artworkLoading == key else { return }
                    self.apply(image, for: track, key: key, source: "thumbnail")
                }
            }
            if let url = await better(track), let cover = await ImageCache.shared.image(for: url), !Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self, self.artworkLoading == key else { return }
                    self.apply(cover, for: track, key: key, source: "cover")
                }
            }
            await MainActor.run { [weak self] in
                if self?.artworkLoading == key { self?.artworkLoading = nil }
            }
        }
    }

    private func apply(_ image: UIImage, for track: Track, key: String, source: String) {
        let art = Self.makeArtwork(image)
        artwork = art
        artworkFor = key
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        guard (info[MPMediaItemPropertyTitle] as? String) == track.title else { return }
        info[MPMediaItemPropertyArtwork] = art
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        widgetPublisher.publishArtwork(image, for: track)
        Self.trace("artwork \(source) \(Int(image.size.width * image.scale))x\(Int(image.size.height * image.scale)) for \"\(track.title)\"")
    }
}
#endif
