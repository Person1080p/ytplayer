#if os(iOS)
import AVFoundation
import Foundation
import YTPCore
import YTPPlayback

/// The backend while casting: the song plays on the Google Cast receiver, which fetches it itself
/// (`CastMediaMapper`: googlevideo / Plex / Jellyfin links directly, the phone's own files through `CastHTTPServer`).
/// The engine, the state machine, the queue, Now Playing and the remote commands work as with the local backends;
/// this one turns their calls into receiver commands and the receiver's status into `BackendEvent`s
/// (`CastStatusTracker`). No AVPlayer is involved, so nothing here touches `ItemAttachPlan` or the gapless rules: at
/// the end of a song the engine loads the next one (prepared ahead as usual) onto the receiver.
@MainActor
final class CastBackend: PlaybackBackend {
    var onEvent: ((BackendEvent) -> Void)?
    private let cast: CastController
    private var current: PreparedItem?
    private var generation: Int?
    private var plan: CastMediaPlan?
    private var tracker: CastStatusTracker?
    private var preloaded: PreparedItem?
    private var wantsPlay = false
    private var position: Double?
    private var duration: Double?
    private var pendingSeek: (target: Double, at: Date)?
    private var sendTask: Task<Void, Never>?
    private var timer: Timer?

    init(cast: CastController) {
        self.cast = cast
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func shutdown() {
        stop()
        timer?.invalidate()
        timer = nil
    }

    var currentTime: Double? { current == nil ? nil : position }
    var preloadedUID: String? { preloaded?.uid }
    var isBroken: Bool { false }

    func isUsable(generation g: Int) -> Bool {
        generation == g && current != nil && cast.isConnected && !(tracker?.isFinished ?? false)
    }

    func load(_ item: PreparedItem, generation g: Int, autoplay: Bool, startAt: Double, fadeSeconds: Double) {
        if let old = current, old !== item { old.release() }
        if preloaded === item { preloaded = nil }
        current = item
        generation = g
        wantsPlay = autoplay
        position = startAt
        duration = item.realDuration
        pendingSeek = nil
        let asset = (item.item.asset as? AVURLAsset)?.url
        let local = asset?.isFileURL == true ? asset : nil
        let sniffed = local.flatMap { ItemFactory.sniffAudioMIME($0) }
        let plan = CastMediaMapper.plan(for: item.source, localAsset: local, sniffedMIME: sniffed)
        send(plan, item: item, generation: g, startAt: startAt)
    }

    /// Resolves the plan to a URL the receiver can open (registering phone-served files) and loads it there.
    private func send(_ plan: CastMediaPlan, item: PreparedItem, generation g: Int, startAt: Double) {
        self.plan = plan
        tracker = nil
        sendTask?.cancel()
        let cast = self.cast
        let track = item.track
        let name = Self.fileName(track, plan: plan)
        let knownDuration = duration
        sendTask = Task { [weak self] in
            async let art = Self.artwork(track, cast: cast)
            guard let url = await cast.url(for: plan.fetch, name: name, mime: plan.contentType) else {
                self?.fail(g, "The phone's Cast server couldn't start (is Wi-Fi on?)")
                return
            }
            let artwork = await art
            guard let self, !Task.isCancelled, self.generation == g, self.current === item else { return }
            var keep = [url]
            if let a = artwork { keep.append(a) }
            cast.keepServed(keep)
            let media = GoogleCastSDK.Media(url: url, contentType: plan.contentType, isLive: plan.isLive, duration: knownDuration,
                                            title: track.title, artist: track.artist, album: track.album, artwork: artwork)
            PlaybackTrace.record("cast", "load \(track.videoId) gen \(g) at \(Int(startAt)) s · \(Self.describe(plan.fetch))")
            guard cast.load(media, autoplay: self.wantsPlay, startAt: startAt) else {
                self.fail(g, "The Cast device isn't connected")
                return
            }
            self.tracker = CastStatusTracker(contentID: url.absoluteString, loadedAt: Date().timeIntervalSince1970)
        }
    }

    /// The cover for the receiver: a web URL directly, a local file (folder art) through the phone's server.
    private static func artwork(_ track: Track, cast: CastController) async -> URL? {
        guard let url = await cast.artworkURL(track.thumbnail) else { return nil }
        if url.scheme == "http" || url.scheme == "https" { return url }
        guard url.isFileURL else { return nil }
        return await cast.url(for: .servedFile(url), name: "cover." + (url.pathExtension.isEmpty ? "jpg" : url.pathExtension),
                              mime: CastMediaMapper.mime(forPath: url.path, fallback: "image/jpeg"))
    }

    private static func fileName(_ track: Track, plan: CastMediaPlan) -> String {
        let ext: String
        switch plan.contentType {
        case "audio/mpeg": ext = "mp3"
        case "audio/flac": ext = "flac"
        case "audio/ogg": ext = "ogg"
        case "audio/webm": ext = "webm"
        case "audio/wav": ext = "wav"
        default: ext = "m4a"
        }
        return "\(track.videoId).\(ext)"
    }

    private static func describe(_ f: CastFetch) -> String {
        switch f {
        case .direct(let u): return "direct \(u.host ?? "?")"
        case .servedFile(let u): return "served file …/\(u.lastPathComponent)"
        case .proxied(let u, _): return "proxied \(u.host ?? "?")"
        }
    }

    private func fail(_ g: Int, _ message: String) {
        guard generation == g else { return }
        tracker = nil
        onEvent?(.failed(generation: g, message: message))
    }

    func preload(_ item: PreparedItem) {
        if let old = preloaded, old !== item { old.release() }
        preloaded = item
    }

    func takePreloaded(uid: String) -> PreparedItem? {
        guard let pre = preloaded, pre.uid == uid else { return nil }
        preloaded = nil
        return pre
    }

    func detachPreloaded(uid: String) -> PreparedItem? { takePreloaded(uid: uid) }

    func cancelPreload() {
        preloaded?.release()
        preloaded = nil
    }

    /// No gapless hand-over on a receiver: the engine loads the next song after `.ended`.
    func adoptPreloaded(uid: String, generation: Int) -> PreparedItem? { nil }

    func play() {
        wantsPlay = true
        if tracker?.isFinished == true, let item = current, let g = generation, let plan {
            // The song ended or was stopped on the receiver: loaded again where it was.
            send(plan, item: item, generation: g, startAt: position ?? 0)
            return
        }
        cast.play()
    }

    func pause() {
        wantsPlay = false
        cast.pause()
    }

    func seek(to seconds: Double) {
        guard current != nil else { return }
        pendingSeek = (seconds, Date())
        position = seconds
        if tracker == nil {
            // Still being sent: it starts at the new spot.
            if let item = current, let g = generation, let plan { send(plan, item: item, generation: g, startAt: seconds) }
            return
        }
        cast.seek(to: seconds, resume: nil)
    }

    func restartCurrent() {
        wantsPlay = true
        pendingSeek = (0, Date())
        position = 0
        cast.seek(to: 0, resume: true)
    }

    func stop() {
        sendTask?.cancel()
        sendTask = nil
        if current != nil, tracker != nil, cast.isConnected { cast.stopMedia() }
        current?.release()
        preloaded?.release()
        current = nil
        preloaded = nil
        generation = nil
        plan = nil
        tracker = nil
        position = nil
        pendingSeek = nil
        wantsPlay = false
    }

    // MARK: status → events

    private func poll() {
        guard let g = generation, var t = tracker else { return }
        let events = t.update(cast.receiverStatus(), wantsPlay: wantsPlay, now: Date().timeIntervalSince1970)
        tracker = t
        for e in events {
            switch e {
            case .ready(let d):
                if let d { duration = d }
                onEvent?(.readyToPlay(generation: g, duration: duration))
            case .playing:
                onEvent?(.playing(generation: g))
            case .paused(let byReceiver):
                // Paused on the TV / speaker / another sender: the phone follows (a pause, not a stall).
                if byReceiver { wantsPlay = false }
                onEvent?(.paused(generation: g))
            case .waiting:
                onEvent?(.waiting(generation: g))
            case .time(let p):
                position = p
                if let s = pendingSeek, abs(p - s.target) < 2 || Date().timeIntervalSince(s.at) > 4 {
                    pendingSeek = nil
                    onEvent?(.seekCompleted(generation: g, target: s.target))
                }
                if pendingSeek == nil {
                    onEvent?(.time(generation: g, position: p, buffered: duration.map { [0...$0] } ?? []))
                }
            case .ended:
                PlaybackTrace.record("cast", "gen \(g) ended on the receiver")
                onEvent?(.ended(generation: g, advancedTo: nil))
            case .failed(let message):
                if let fallback = plan?.usingFallback(), let item = current {
                    // A direct link the receiver couldn't open: through the phone instead, at the same spot.
                    PlaybackTrace.record("cast", "gen \(g): \(message); trying through the phone")
                    send(fallback, item: item, generation: g, startAt: position ?? 0)
                    return
                }
                onEvent?(.failed(generation: g, message: message))
            case .stoppedElsewhere:
                PlaybackTrace.record("cast", "gen \(g) stopped on the receiver")
                wantsPlay = false
                onEvent?(.paused(generation: g))
            }
        }
    }
}
#endif
