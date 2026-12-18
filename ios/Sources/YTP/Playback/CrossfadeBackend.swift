#if os(iOS)
import AVFoundation
import Foundation
import YTPCore
import YTPPlayback

/// Opt-in crossfade (1-12 s, spec-playback 1.4): two `AVPlayer`s, equal-power fades every 50 ms, the next song
/// preloaded paused in the spare player, and the "only the active player (or the one fading out) may play" guard
/// (iOS resumed a preloaded spare by itself after interruptions, commit b4f7cfd). The engine uses it only in the
/// foreground; in the background it goes back to the gapless queue backend.
@MainActor
final class CrossfadeBackend: PlaybackBackend {
    var onEvent: ((BackendEvent) -> Void)?
    private let players = [AVPlayer(), AVPlayer()]
    private var active = 0
    private var current: ItemWatcher?
    private var spareItem: PreparedItem?
    private var pendingStart: Double?
    private var wantsPlay = false
    private var timer: Timer?
    private var fadeTimer: Timer?
    private var fade: (old: Int, oldItem: PreparedItem?, start: Date?, seconds: Double)?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private let chaser = SeekChaser()

    init() {
        for p in players {
            p.automaticallyWaitsToMinimizeStalling = true
            p.actionAtItemEnd = .pause
            // Audio only: rendered here and sent over AirPlay 2, never handed off as a URL (see QueuePlayerBackend).
            p.allowsExternalPlayback = false
        }
        chaser.onCompleted = { [weak self] t in
            guard let self, let g = self.current?.generation else { return }
            self.onEvent?(.seekCompleted(generation: g, target: t))
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil,
                                                             queue: .main) { [weak self] note in
            let ended = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated { self?.itemEnded(ended) }
        }
        failObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil,
                                                              queue: .main) { [weak self] note in
            let failed = note.object.map { ObjectIdentifier($0 as AnyObject) }
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated { self?.itemFailedToEnd(failed, message: message) }
        }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func shutdown() {
        stop()
        timer?.invalidate()
        timer = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        endObserver = nil
        failObserver = nil
    }

    private var player: AVPlayer { players[active] }
    private var spare: AVPlayer { players[1 - active] }

    var currentTime: Double? {
        guard let cur = current, player.currentItem === cur.prepared.item else { return nil }
        let t = player.currentTime().seconds
        return t.isFinite ? t : nil
    }

    func setPlaybackRate(_ rate: Double) {
        for p in players {
            AudioMixProcessor.applyPlaybackSpeed(rate, to: p, item: p.currentItem)
        }
    }

    func setVolume(_ volume: Float) {
        if fade == nil {
            player.volume = min(1, max(0, volume))
        }
    }

    var preloadedUID: String? { spareItem?.uid }

    var isBroken: Bool { players.contains { $0.status == .failed } }

    func isUsable(generation: Int) -> Bool {
        guard let cur = current, cur.generation == generation, player.currentItem === cur.prepared.item else { return false }
        return ItemWatcher.playable(cur.prepared.item, in: player)
    }

    func load(_ item: PreparedItem, generation: Int, autoplay: Bool, startAt: Double, fadeSeconds: Double) {
        chaser.reset()
        let canFade = fadeSeconds > 0 && autoplay && player.timeControlStatus == .playing && current != nil
        if !canFade { endFade() }
        let old = current?.prepared
        let oldIndex = active
        if spare.currentItem === item.item {
            active = 1 - active
        } else if canFade {
            set(item, on: spare)
            active = 1 - active
        } else {
            set(item, on: player)
        }
        if spareItem === item { spareItem = nil }
        current = ItemWatcher(prepared: item, generation: generation)
        pendingStart = startAt > 0.5 ? startAt : nil
        wantsPlay = autoplay
        if canFade {
            player.volume = 0
            fade = (oldIndex, old, nil, fadeSeconds)
            startFadeTimer()
        } else {
            player.volume = 1
            if oldIndex != active {
                players[oldIndex].pause()
                players[oldIndex].replaceCurrentItem(with: nil)
            }
            if let old, old !== item { old.release() }
        }
        if autoplay && pendingStart == nil { ItemWatcher.start(player, item: item.item) } else { player.pause() }
        poll()
    }

    func preload(_ item: PreparedItem) {
        guard fade == nil else { return }
        if let old = spareItem, old !== item { old.release() }
        spareItem = item
        spare.pause()
        spare.volume = 1
        set(item, on: spare)
    }

    /// Makes `prepared` the current item of `p` without ever handing AVFoundation an item that was attached before
    /// (the queue player's prepared next song after a background → foreground switch, the other player of this
    /// backend): such an item is replaced by a fresh one on the same asset (`ItemAttachPlan`).
    private func set(_ prepared: PreparedItem, on p: AVPlayer) {
        let plan = ItemAttachPlan.plan(isCurrent: p.currentItem === prepared.item, isQueued: false, everAttached: prepared.everAttached)
        guard plan != .keepCurrent else { return }
        p.replaceCurrentItem(with: prepared.itemForInserting())
        if plan == .insertFresh {
            PlaybackTrace.record("queue", "\(prepared.uid): fresh player item #\(prepared.renewals) for the crossfade player (the old one was attached before)")
        }
    }

    func takePreloaded(uid: String) -> PreparedItem? {
        guard let s = spareItem, s.uid == uid, s.item.status != .failed else { return nil }
        // Stays in the spare player: `load` swaps players for an instant start.
        return s
    }

    func detachPreloaded(uid: String) -> PreparedItem? {
        guard let s = spareItem, s.uid == uid, s.item.status != .failed, fade == nil else { return nil }
        spareItem = nil
        if spare.currentItem === s.item { spare.replaceCurrentItem(with: nil) }
        return s
    }

    func cancelPreload() {
        guard let s = spareItem else { return }
        spareItem = nil
        if spare.currentItem === s.item && fade == nil { spare.replaceCurrentItem(with: nil) }
        s.release()
    }

    func adoptPreloaded(uid: String, generation: Int) -> PreparedItem? { nil }

    func play() {
        wantsPlay = true
        if let cur = current?.prepared, cur.isAtEnd {
            cur.item.seek(to: .zero, completionHandler: nil)
        }
        if pendingStart == nil { ItemWatcher.start(player, item: player.currentItem) }
    }

    func pause() {
        wantsPlay = false
        endFade()
        for p in players { p.pause() }
    }

    func seek(to seconds: Double) {
        endFade()
        guard let item = current?.prepared.item else { return }
        if item.status != .readyToPlay {
            pendingStart = seconds
            return
        }
        chaser.seek(item, to: seconds)
    }

    func restartCurrent() {
        guard let item = current?.prepared.item else { return }
        endFade()
        // Through the chaser, so its completion unpins the engine's 0 (the end-of-song observations are ignored).
        chaser.reset()
        chaser.seek(item, to: 0)
        wantsPlay = true
        player.play()
    }

    func stop() {
        endFade()
        for p in players {
            p.pause()
            p.replaceCurrentItem(with: nil)
        }
        current?.prepared.release()
        spareItem?.release()
        current = nil
        spareItem = nil
        pendingStart = nil
        wantsPlay = false
    }

    // MARK: fade

    private func startFadeTimer() {
        fadeTimer?.invalidate()
        let t = Timer(timeInterval: CrossfadeCurve.stepInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fadeStep() }
        }
        RunLoop.main.add(t, forMode: .common)
        fadeTimer = t
    }

    private func fadeStep() {
        guard var f = fade else { return }
        if f.start == nil {
            // The clock starts once the new song is actually playing, so a slow start doesn't cut the old one short.
            guard player.timeControlStatus == .playing, player.currentTime().seconds > 0 else { return }
            f.start = Date()
            fade = f
        }
        let t = CrossfadeCurve.progress(start: f.start, now: Date(), seconds: f.seconds)
        let g = CrossfadeCurve.gains(progress: t)
        player.volume = Float(g.incoming)
        let old = players[f.old]
        old.volume = Float(g.outgoing)
        let oldEnded: Bool = {
            guard let item = old.currentItem else { return true }
            if let p = f.oldItem, p.item === item { return p.isAtEnd }
            return item.duration.seconds.isFinite && item.currentTime() >= item.duration
        }()
        if t >= 1 || oldEnded { endFade() }
    }

    private func endFade() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        guard let f = fade else { return }
        fade = nil
        let old = players[f.old]
        old.pause()
        old.volume = 1
        if f.old != active { old.replaceCurrentItem(with: nil) }
        player.volume = 1
        f.oldItem?.release()
    }

    // MARK: polling

    private func itemEnded(_ id: ObjectIdentifier?) {
        guard let cur = current, id == ObjectIdentifier(cur.prepared.item) else { return }
        onEvent?(.ended(generation: cur.generation, advancedTo: nil))
    }

    private func itemFailedToEnd(_ id: ObjectIdentifier?, message: String?) {
        guard let cur = current, id == ObjectIdentifier(cur.prepared.item), cur.takeFailure() else { return }
        onEvent?(.failed(generation: cur.generation, message: message ?? "The song stopped playing"))
    }

    private func poll() {
        // Guard: only the active player, or the one fading out, may play.
        let inactive = 1 - active
        if fade?.old != inactive, players[inactive].timeControlStatus != .paused { players[inactive].pause() }
        guard let cur = current else { return }
        if let start = pendingStart, cur.prepared.item.status == .readyToPlay {
            pendingStart = nil
            let item = cur.prepared.item
            item.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.current?.prepared.item === item else { return }
                        // A seek made before the item was ready ends here: unpin the engine's seek target.
                        if finished, let g = self.current?.generation { self.onEvent?(.seekCompleted(generation: g, target: start)) }
                        if self.wantsPlay { ItemWatcher.start(self.player, item: item) }
                    }
                }
            }
        }
        if let s = spareItem, fade == nil, s.item.status == .failed || s.item.error != nil {
            // The prepared next item failed while it waited: dropped and reported (prepared again from the next source).
            spareItem = nil
            if spare.currentItem === s.item { spare.replaceCurrentItem(with: nil) }
            let message = PlaybackTrace.describe(s.item.error) + PlaybackTrace.errorLog(s.item)
            s.release()
            onEvent?(.preloadFailed(uid: s.uid, source: s.source.audioSource, message: message))
        }
        let isCurrent = player.currentItem === cur.prepared.item
        for e in cur.poll(player: player, isCurrent: isCurrent, suppressTime: pendingStart != nil, wantsPlay: wantsPlay,
                          holding: pendingStart != nil) { onEvent?(e) }
    }
}
#endif
