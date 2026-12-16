#if os(iOS)
import Foundation
import MediaPlayer
import YTPCore

/// `MPRemoteCommandCenter` wiring (spec-playback 1.10): play, pause, toggle, next (no "End of queue" toast),
/// previous (4 s rule), scrubbing, like, repeat, shuffle (= shuffle upcoming). Skip ±10 s stays off so the lock
/// screen shows previous/next. CarPlay uses the same commands.
@MainActor
final class RemoteCommands {
    struct Handlers {
        var play: () -> Void
        var pause: () -> Void
        var toggle: () -> Void
        var next: () -> Void
        var previous: () -> Void
        var seek: (Double) -> Void
        var like: (Bool) -> Void
        var repeatMode: (RepeatMode) -> Void
        var shuffle: () -> Void
    }

    private var installed = false

    func install(_ h: Handlers) {
        guard !installed else { return }
        installed = true
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { _ in MainActor.assumeIsolated { h.play() }; return .success }
        c.pauseCommand.addTarget { _ in MainActor.assumeIsolated { h.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { _ in MainActor.assumeIsolated { h.toggle() }; return .success }
        c.nextTrackCommand.addTarget { _ in MainActor.assumeIsolated { h.next() }; return .success }
        c.previousTrackCommand.addTarget { _ in MainActor.assumeIsolated { h.previous() }; return .success }
        c.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            MainActor.assumeIsolated { h.seek(t) }
            return .success
        }
        c.likeCommand.localizedTitle = "Add to library"
        c.likeCommand.localizedShortTitle = "Like"
        c.likeCommand.addTarget { _ in
            MainActor.assumeIsolated {
                let liked = MPRemoteCommandCenter.shared().likeCommand.isActive
                h.like(!liked)
            }
            return .success
        }
        c.changeRepeatModeCommand.addTarget { event in
            guard let e = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            let mode: RepeatMode
            switch e.repeatType {
            case .one: mode = .one
            case .all: mode = .all
            default: mode = .off
            }
            MainActor.assumeIsolated { h.repeatMode(mode) }
            return .success
        }
        c.changeShuffleModeCommand.addTarget { _ in
            MainActor.assumeIsolated { h.shuffle() }
            return .success
        }
        // Enabled from launch for the app's lifetime (iOS routes headphone / car play buttons to the app that owns
        // Now Playing and has these handlers).
        for cmd in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.previousTrackCommand] { cmd.isEnabled = true }
        c.skipForwardCommand.isEnabled = false
        c.skipBackwardCommand.isEnabled = false
        c.seekForwardCommand.isEnabled = false
        c.seekBackwardCommand.isEnabled = false
        c.dislikeCommand.isEnabled = false
        c.bookmarkCommand.isEnabled = false
        PlaybackTrace.record("remote", "commands registered: play pause toggle next previous position like repeat shuffle"
            + " · app state \(PlaybackTrace.appState)")
    }

    /// Enables/disables per the queue and track (next is off at the end without autoplay or repeat; no scrubbing on lives).
    func refresh(queue: Queue, snapshot: PlayerSnapshot, liked: Bool) {
        let c = MPRemoteCommandCenter.shared()
        let hasItem = queue.current != nil
        // Play / pause / toggle / previous are never disabled (an empty or not yet restored queue just ignores them):
        // a disabled play command lets iOS give the button to another app.
        c.playCommand.isEnabled = true
        c.pauseCommand.isEnabled = true
        c.togglePlayPauseCommand.isEnabled = true
        c.nextTrackCommand.isEnabled = hasItem && (queue.nextItem != nil || queue.autoplay || queue.repeatMode == .all)
        c.previousTrackCommand.isEnabled = true
        c.changePlaybackPositionCommand.isEnabled = hasItem && !snapshot.isLive && snapshot.duration > 0
        c.likeCommand.isEnabled = hasItem
        c.likeCommand.isActive = liked
        c.changeRepeatModeCommand.isEnabled = hasItem
        switch queue.repeatMode {
        case .off: c.changeRepeatModeCommand.currentRepeatType = .off
        case .all: c.changeRepeatModeCommand.currentRepeatType = .all
        case .one: c.changeRepeatModeCommand.currentRepeatType = .one
        }
        c.changeShuffleModeCommand.isEnabled = queue.remaining > 1
        c.changeShuffleModeCommand.currentShuffleType = .off
        let enabled = "next \(c.nextTrackCommand.isEnabled ? "on" : "off") · position \(c.changePlaybackPositionCommand.isEnabled ? "on" : "off")"
            + " · like \(c.likeCommand.isEnabled ? (liked ? "on, liked" : "on") : "off")"
        if enabled != lastEnabled {
            lastEnabled = enabled
            PlaybackTrace.record("remote", "enabled: play pause toggle previous on · \(enabled)")
        }
    }

    private var lastEnabled = ""
}
#endif
