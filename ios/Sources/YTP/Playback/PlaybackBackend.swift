#if os(iOS)
import AVFoundation
import Foundation
import YTPCore
import YTPPlayback

/// What the engine needs from an audio backend. Every event carries the generation of the item it is about.
@MainActor
protocol PlaybackBackend: AnyObject {
    var onEvent: ((BackendEvent) -> Void)? { get set }
    /// The current item's time, nil when nothing is loaded.
    var currentTime: Double? { get }
    var preloadedUID: String? { get }
    /// The AVPlayer itself failed (`status == .failed`): it can't play anything any more and must be replaced.
    var isBroken: Bool { get }
    /// The item of `generation` is in the player in a state that can play (not failed, the player not dead, the item
    /// in the player or ended and re-insertable). A user play on an unusable backend rebuilds the pipeline.
    func isUsable(generation: Int) -> Bool

    func load(_ item: PreparedItem, generation: Int, autoplay: Bool, startAt: Double, fadeSeconds: Double)
    func preload(_ item: PreparedItem)
    /// Hands out the prepared next item for a regular load (no gapless advance happened).
    func takePreloaded(uid: String) -> PreparedItem?
    /// Hands the prepared next item over to another backend (crossfade ↔ gapless switch at a track boundary): it is
    /// taken out of this backend's players without being released.
    func detachPreloaded(uid: String) -> PreparedItem?
    func cancelPreload()
    func adoptPreloaded(uid: String, generation: Int) -> PreparedItem?
    func play()
    func pause()
    func seek(to seconds: Double)
    func restartCurrent()
    func stop()
    func setPlaybackRate(_ rate: Double)
    func setVolume(_ volume: Float)
}

extension PlaybackBackend {
    func setPlaybackRate(_ rate: Double) {}
    func setVolume(_ volume: Float) {}
}

/// Watches one AVPlayer + item pair by polling (4 Hz) and turns changes into `BackendEvent`s. Polling avoids KVO
/// callbacks on arbitrary threads and catches stalls the system reports late.
@MainActor
final class ItemWatcher {
    let generation: Int
    let prepared: PreparedItem
    private var lastStatus: AVPlayerItem.Status = .unknown
    private var lastControl: AVPlayer.TimeControlStatus?
    private var reportedReady = false
    private var reportedFailure = false

    init(prepared: PreparedItem, generation: Int) {
        self.prepared = prepared
        self.generation = generation
    }

    /// Events for this poll. `isCurrent`: the player's current item is this one. `wantsPlay`: the backend was asked to
    /// play (a rate of 0 is then not a pause). `holding`: the backend keeps the item paused on purpose until its start
    /// seek has landed.
    func poll(player: AVPlayer, isCurrent: Bool, suppressTime: Bool, wantsPlay: Bool, holding: Bool) -> [BackendEvent] {
        let item = prepared.item
        var out: [BackendEvent] = []
        if player.status == .failed, takeFailure() {
            // The player itself died (it can't play any item now): the engine rebuilds it on the reload.
            out.append(.failed(generation: generation, message: "player failed: " + (player.error?.localizedDescription ?? "unknown error")))
            return out
        }
        if item.status != lastStatus {
            lastStatus = item.status
            PlaybackTrace.record("item", "gen \(generation) \(prepared.uid) status \(PlaybackTrace.status(item))"
                + (item.status == .failed ? " · \(PlaybackTrace.describe(item.error))\(PlaybackTrace.errorLog(item))" : "")
                + (isCurrent ? "" : " (waiting as next)"))
            switch item.status {
            case .readyToPlay where !reportedReady:
                reportedReady = true
                out.append(.readyToPlay(generation: generation, duration: prepared.checkedDuration()))
            case .failed where !reportedFailure:
                reportedFailure = true
                out.append(.failed(generation: generation, message: item.error?.localizedDescription ?? "The song couldn't play"))
            default:
                break
            }
        }
        guard isCurrent else { return out }
        let control = player.timeControlStatus
        // Held paused until the start seek lands: not recorded, so the state after the hold is reported fresh.
        if control != lastControl, !(control == .paused && holding) {
            lastControl = control
            PlaybackTrace.record("control", "gen \(generation) \(PlaybackTrace.control(player)) wantsPlay \(wantsPlay) item \(PlaybackTrace.status(item))"
                + (item.error != nil ? " · \(PlaybackTrace.describe(item.error))" : ""))
            switch control {
            case .playing: out.append(.playing(generation: generation))
            case .paused:
                if !wantsPlay {
                    // Asked for (user, remote command, interruption, headphones out).
                    out.append(.paused(generation: generation))
                } else if item.status == .failed || item.error != nil {
                    // The item stopped with an error without a status change (e.g. failed to play to its end).
                    if takeFailure() {
                        out.append(.failed(generation: generation, message: item.error?.localizedDescription ?? "The song stopped playing"))
                    }
                } else if !prepared.isAtEnd {
                    // Nobody asked for this pause (an item swap, a route change settling): not a pause. At the end
                    // of the item the end-of-item notification drives what happens next.
                    out.append(.halted(generation: generation))
                }
            case .waitingToPlayAtSpecifiedRate:
                if player.reasonForWaitingToPlay == .toMinimizeStalls || player.reasonForWaitingToPlay == .evaluatingBufferingRate {
                    out.append(.waiting(generation: generation))
                }
            @unknown default: break
            }
        }
        if !suppressTime {
            let t = item.currentTime().seconds
            if t.isFinite {
                out.append(.time(generation: generation, position: max(0, t), buffered: Self.buffered(item)))
            }
        }
        return out
    }

    /// Forget the last reported control status, so the next poll reports it again (after adopting an item).
    func resetControl() { lastControl = nil }

    func markFailedReported() { reportedFailure = true }

    /// True the first time a failure of this item is reported (the poll and the failed-to-end notification share it).
    func takeFailure() -> Bool {
        guard !reportedFailure else { return false }
        reportedFailure = true
        return true
    }

    /// Starts the player: at once for a local file or an item that has enough buffered (`playImmediately`, no
    /// waiting to minimise stalls), else `play()` (the rate is 1 either way, so the play intent holds while it buffers).
    /// The item can still be played by its player (no failure, no error).
    static func playable(_ item: AVPlayerItem, in player: AVPlayer) -> Bool {
        player.status != .failed && item.status != .failed && item.error == nil
    }

    static func start(_ player: AVPlayer, item: AVPlayerItem?) {
        let isFile = (item?.asset as? AVURLAsset)?.url.isFileURL ?? false
        let targetRate = player.defaultRate > 0 ? player.defaultRate : 1
        if let item, isFile || (item.status == .readyToPlay && item.isPlaybackLikelyToKeepUp) {
            player.playImmediately(atRate: targetRate)
        } else {
            player.play()
        }
    }

    static func buffered(_ item: AVPlayerItem) -> [ClosedRange<Double>] {
        item.loadedTimeRanges.compactMap { v in
            let r = v.timeRangeValue
            let a = r.start.seconds, b = (r.start + r.duration).seconds
            guard a.isFinite, b.isFinite, b >= a else { return nil }
            return a...b
        }
    }
}

/// Chases seeks: while one is running only the latest target is kept and sought next (rapid scrubbing). User seeks
/// are sample-accurate (zero tolerance), so the player lands where the bar shows. AVFoundation calls the completion
/// handler on a queue of its own; it hops to the main actor before touching any state.
@MainActor
final class SeekChaser {
    private var running = false
    private var next: Double?
    /// Bumped by `reset` (a new item): completions of seeks on the old item are ignored.
    private var epoch = 0
    /// The seek reached its target (`finished`). An interrupted seek reports nothing: the engine's pin then ends on
    /// the first observation at the target, or its safety timeout.
    var onCompleted: ((Double) -> Void)?

    func seek(_ item: AVPlayerItem, to t: Double) {
        if running {
            next = t
            return
        }
        running = true
        let started = epoch
        let target = CMTime(seconds: t, preferredTimescale: 600)
        item.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.epoch == started else { return }
                    self.running = false
                    if let n = self.next, let item {
                        self.next = nil
                        self.seek(item, to: n)
                    } else if finished {
                        self.onCompleted?(t)
                    }
                }
            }
        }
    }

    func reset() {
        epoch += 1
        running = false
        next = nil
    }
}
#endif
