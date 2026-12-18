#if os(iOS)
import AVFoundation
import Foundation
import YTPCore
import YTPPlayback

/// The default backend: one `AVQueuePlayer` holding at most two items (current + pre-inserted next). Gapless, and it
/// keeps advancing while the app is in the background (spec-playback 1.4).
@MainActor
final class QueuePlayerBackend: PlaybackBackend {
    var onEvent: ((BackendEvent) -> Void)?
    let player = AVQueuePlayer()
    private var current: ItemWatcher?
    /// Generation of the current item; nil between a gapless advance and the engine adopting it.
    private var currentGeneration: Int?
    private var preloaded: PreparedItem?
    private var pendingStart: Double?
    private var wantsPlay = false
    private var timer: Timer?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private let chaser = SeekChaser()
    private weak var reportedDownloaded: PreparedItem?
    /// Test hook (`scripts/mac-sim-run.sh --boundary-race`, launch argument `-ytpBoundaryRace YES`): the end-of-item
    /// handler acts as if the queue player hadn't advanced yet (the iOS 27 device case: mediaplaybackd's queue
    /// mid-update), so the engine's load of the next song meets the item the queue player already plays. Inert unless
    /// the argument is passed.
    private let simulateBoundaryRace = UserDefaults.standard.bool(forKey: "ytpBoundaryRace")

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .advance
        // Audio only: never hand an item's URL to an AirPlay receiver ("external playback" is the AirPlay video mode;
        // a receiver couldn't open `ytpaudio://` or file URLs anyway). AirPlay 2 gets the audio rendered here,
        // through the long-form audio route (`AudioSessionController`).
        player.allowsExternalPlayback = false
        chaser.onCompleted = { [weak self] t in
            guard let self, let g = self.currentGeneration else { return }
            self.onEvent?(.seekCompleted(generation: g, target: t))
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil,
                                                             queue: .main) { [weak self] note in
            let ended = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated { self?.itemEnded(ended) }
        }
        // A stream that breaks mid-song (expired URL, dropped connection) often ends here without the item's status
        // changing: without this the player would just sit at rate 0 instead of going down the recovery ladder.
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

    /// Stops polling and observing (the engine keeps its backends for the app's lifetime; this is for rebuilds).
    func shutdown() {
        stop()
        timer?.invalidate()
        timer = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        endObserver = nil
        failObserver = nil
    }

    var currentTime: Double? {
        guard let cur = current, player.currentItem === cur.prepared.item else { return nil }
        let t = player.currentTime().seconds
        return t.isFinite ? t : nil
    }

    func setPlaybackRate(_ rate: Double) {
        AudioMixProcessor.applyPlaybackSpeed(rate, to: player, item: player.currentItem)
    }

    func setVolume(_ volume: Float) {
        player.volume = min(1, max(0, volume))
    }

    var preloadedUID: String? { preloaded?.uid }

    var isBroken: Bool { player.status == .failed }

    func isUsable(generation: Int) -> Bool {
        guard let cur = current, currentGeneration == generation, ItemWatcher.playable(cur.prepared.item, in: player) else { return false }
        // Ended and dropped by the queue player: `play` puts it back.
        return player.currentItem === cur.prepared.item || player.currentItem == nil
    }

    func load(_ item: PreparedItem, generation: Int, autoplay: Bool, startAt: Double, fadeSeconds: Double) {
        if let old = current?.prepared, old !== item { old.release() }
        chaser.reset()
        if ItemAttachPlan.plan(isCurrent: player.currentItem === item.item, isQueued: false, everAttached: item.everAttached) == .keepCurrent {
            // The queue player already advanced into this item by itself (the end-of-item notification and the engine's
            // load raced at the boundary): adopt it. Inserting it again would raise an Objective-C exception and abort.
            for other in player.items() where other !== item.item && other !== preloaded?.item { player.remove(other) }
            PlaybackTrace.record("queue", "load \(item.uid): already the queue player's current item; adopted (nothing inserted)")
        } else {
            player.removeAllItems()
            attach(item, after: nil)
        }
        if let pre = preloaded, pre !== item {
            if pre.uid == item.uid || pre.item.status == .failed {
                // A prepared copy of the item now loading (or a broken one) must not follow it in the queue.
                preloaded = nil
                player.remove(pre.item)
                pre.release()
            } else if player.currentItem === item.item || player.items().contains(item.item) {
                attach(pre, after: item.item)
            }
        } else if preloaded === item {
            preloaded = nil
        }
        current = ItemWatcher(prepared: item, generation: generation)
        currentGeneration = generation
        pendingStart = startAt > 0.5 ? startAt : nil
        wantsPlay = autoplay
        // The rate goes to 1 right away (the intent), or after the start seek landed (`poll`).
        if autoplay && pendingStart == nil { ItemWatcher.start(player, item: item.item) } else { player.pause() }
        poll()
    }

    func preload(_ item: PreparedItem) {
        if let old = preloaded, old !== item {
            player.remove(old.item)
            old.release()
        }
        preloaded = item
        if let cur = current?.prepared.item, player.items().contains(cur), attach(item, after: cur) {
            PlaybackTrace.record("preload", "inserted \(item.uid) after the current item (\(PlaybackTrace.describe(item.source)))"
                + (item.renewals > 0 ? " · fresh item #\(item.renewals)" : ""))
        } else {
            PlaybackTrace.record("preload", "held \(item.uid) (current item not in the queue player; inserted at the next load)")
        }
    }

    func takePreloaded(uid: String) -> PreparedItem? {
        guard let pre = preloaded, pre.uid == uid, pre.item.status != .failed else { return nil }
        preloaded = nil
        // Already playing (the queue player advanced into it): left where it is, `load` adopts it.
        if player.currentItem !== pre.item { player.remove(pre.item) }
        return pre
    }

    /// For another backend: taken out of this player entirely (the other backend inserts a fresh item on its asset).
    func detachPreloaded(uid: String) -> PreparedItem? {
        guard let pre = preloaded, pre.uid == uid, pre.item.status != .failed else { return nil }
        preloaded = nil
        player.remove(pre.item)
        return pre
    }

    func cancelPreload() {
        guard let pre = preloaded else { return }
        preloaded = nil
        player.remove(pre.item)
        pre.release()
    }

    func adoptPreloaded(uid: String, generation: Int) -> PreparedItem? {
        guard let cur = current, cur.prepared.uid == uid, currentGeneration == nil else { return nil }
        current = ItemWatcher(prepared: cur.prepared, generation: generation)
        currentGeneration = generation
        poll()
        return cur.prepared
    }

    func play() {
        wantsPlay = true
        if let cur = current?.prepared, player.currentItem == nil {
            // The last item ended and was removed: play it again from the start (a fresh item: the ended one was
            // attached already).
            if attach(cur, after: nil) { cur.item.seek(to: .zero, completionHandler: nil) }
        }
        if pendingStart == nil { ItemWatcher.start(player, item: player.currentItem) }
    }

    func pause() {
        wantsPlay = false
        player.pause()
    }

    func seek(to seconds: Double) {
        guard let item = current?.prepared.item else { return }
        if item.status != .readyToPlay {
            pendingStart = seconds
            return
        }
        chaser.seek(item, to: seconds)
    }

    func restartCurrent() {
        guard let prepared = current?.prepared else { return }
        if player.currentItem !== prepared.item {
            player.removeAllItems()
            attach(prepared, after: nil)
        }
        // Through the chaser, so its completion unpins the engine's 0 (the end-of-song observations are ignored).
        chaser.reset()
        chaser.seek(prepared.item, to: 0)
        wantsPlay = true
        player.play()
    }

    func stop() {
        player.pause()
        player.removeAllItems()
        current?.prepared.release()
        preloaded?.release()
        current = nil
        currentGeneration = nil
        preloaded = nil
        pendingStart = nil
        wantsPlay = false
        chaser.reset()
    }

    // MARK: internals

    /// Inserts `prepared` after `after` (nil: at the head) without ever inserting an item twice (`ItemAttachPlan`):
    /// nothing when it is already in the queue, else the item itself or, if it was attached before, a fresh item on
    /// the same asset. `canInsert` guards every insert (a refusal gets one fresh item, then gives up). Returns whether
    /// the item is in the queue player afterwards.
    @discardableResult
    private func attach(_ prepared: PreparedItem, after: AVPlayerItem?) -> Bool {
        let queued = player.items()
        let plan = ItemAttachPlan.plan(isCurrent: player.currentItem === prepared.item,
                                       isQueued: queued.contains { $0 === prepared.item }, everAttached: prepared.everAttached)
        switch plan {
        case .keepCurrent, .keepQueued: return true
        case .insert, .insertFresh: break
        }
        let anchor = after.flatMap { a in queued.contains { $0 === a } ? a : nil }
        var item = prepared.itemForInserting()
        if !player.canInsert(item, after: anchor) {
            item = prepared.itemForInserting(fresh: true)
            guard player.canInsert(item, after: anchor) else {
                PlaybackTrace.record("queue", "can't insert \(prepared.uid) (the queue player refused a fresh item too)")
                return false
            }
        }
        player.insert(item, after: anchor)
        if plan == .insertFresh || prepared.renewals > 0 {
            PlaybackTrace.record("queue", "\(prepared.uid): fresh player item #\(prepared.renewals) on the same asset (the old one was attached before)")
        }
        return true
    }

    /// The prepared next item failed while it waited (a URL that errored, a file that can't be opened): taken out of
    /// the queue player (so it can't advance into a dead item) and reported, so the engine prepares the song again
    /// from the next source before the boundary.
    private func checkPreloaded() {
        guard let pre = preloaded, pre.item.status == .failed || pre.item.error != nil else { return }
        preloaded = nil
        player.remove(pre.item)
        let message = PlaybackTrace.describe(pre.item.error) + PlaybackTrace.errorLog(pre.item)
        pre.release()
        onEvent?(.preloadFailed(uid: pre.uid, source: pre.source.audioSource, message: message))
    }

    private func itemEnded(_ id: ObjectIdentifier?) {
        guard let cur = current, let g = currentGeneration, id == ObjectIdentifier(cur.prepared.item) else { return }
        var advanced: String?
        if let pre = preloaded, !simulateBoundaryRace, ItemAttachPlan.advancedInto(isCurrent: player.currentItem === pre.item,
                                                            isQueued: player.items().contains(pre.item),
                                                            failed: pre.item.status == .failed) {
            advanced = pre.uid
            cur.prepared.release()
            current = ItemWatcher(prepared: pre, generation: -1)
            currentGeneration = nil
            preloaded = nil
        }
        PlaybackTrace.record("boundary", "item ended gen \(g); queue player \(advanced.map { "advanced to \($0) (status \(PlaybackTrace.status(player.currentItem)))" } ?? "has no prepared next item")")
        onEvent?(.ended(generation: g, advancedTo: advanced))
    }

    private func itemFailedToEnd(_ id: ObjectIdentifier?, message: String?) {
        guard let cur = current, let g = currentGeneration, g == cur.generation, id == ObjectIdentifier(cur.prepared.item),
              cur.takeFailure() else { return }
        onEvent?(.failed(generation: g, message: message ?? "The song stopped playing"))
    }

    private func poll() {
        guard let cur = current else { return }
        let isCurrent = player.currentItem === cur.prepared.item
        if let start = pendingStart, cur.prepared.item.status == .readyToPlay {
            pendingStart = nil
            let item = cur.prepared.item
            item.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.current?.prepared.item === item else { return }
                        // A seek made before the item was ready ends here: unpin the engine's seek target.
                        if finished, let g = self.currentGeneration { self.onEvent?(.seekCompleted(generation: g, target: start)) }
                        if self.wantsPlay { ItemWatcher.start(self.player, item: item) }
                    }
                }
            }
        }
        checkPreloaded()
        guard let g = currentGeneration, g == cur.generation else { return }
        for e in cur.poll(player: player, isCurrent: isCurrent, suppressTime: pendingStart != nil, wantsPlay: wantsPlay,
                          holding: pendingStart != nil) { onEvent?(e) }
        if let pre = preloaded, reportedDownloaded !== pre, pre.item.status == .readyToPlay {
            if let d = pre.checkedDuration(), let last = ItemWatcher.buffered(pre.item).last, last.upperBound >= d - 1 {
                reportedDownloaded = pre
                onEvent?(.preloadDownloaded(uid: pre.uid))
            }
        }
    }
}
#endif
