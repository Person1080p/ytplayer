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
    var artworkURL: (String?) async -> URL? = { _ in nil }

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
            }
            return
        }
        let duration = snapshot.duration > 0 ? snapshot.duration : Double(track.duration ?? 0)
        let state = Pushed(uid: snapshot.currentUID, playing: snapshot.playing, rolling: snapshot.playing && !snapshot.buffering,
                           duration: Int(duration.rounded()),
                           isLive: snapshot.isLive, index: queue.index, count: queue.items.count)
        guard force || state != last else { return }
        let trackChanged = state.uid != last?.uid
        last = state
        if trackChanged, artworkFor != track.thumbnail {
            artwork = nil
            artworkFor = nil
            loadArtwork(track)
        }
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
    }

    /// MediaPlayer calls the request handler on its own queue (`_onQueue_pushNowPlayingInfoAndRetry`). A closure
    /// written inside this @MainActor class would be inferred main-actor isolated, and Swift 6 traps
    /// (`_dispatch_assert_queue_fail`) the moment it is called off the main thread: the handler is made here, in a
    /// nonisolated context, so it is a plain closure that only returns the image.
    nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: CGSize(width: 544, height: 544)) { @Sendable _ in image }
    }

    private func loadArtwork(_ track: Track) {
        artworkTask?.cancel()
        guard let thumb = track.thumbnail else { return }
        let resolve = artworkURL
        artworkTask = Task { [weak self] in
            guard let url = await resolve(thumb), let image = await ImageCache.shared.image(for: url), !Task.isCancelled else { return }
            guard let self, self.last?.uid != nil else { return }
            let art = Self.makeArtwork(image)
            self.artwork = art
            self.artworkFor = thumb
            var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            guard (info[MPMediaItemPropertyTitle] as? String) == track.title else { return }
            info[MPMediaItemPropertyArtwork] = art
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }
}
#endif
