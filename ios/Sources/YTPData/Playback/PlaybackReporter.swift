import Foundation
import YTPCore

/// Optional callback for `start` events of Spotify songs (album art on first play); wired by `DataServices`.
public final class SpotifyArtHook: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (String) async -> Void)?
    public init() {}
    public func set(_ h: @escaping @Sendable (String) async -> Void) { lock.withLock { handler = h } }
    func fire(_ id: String) { if let h = lock.withLock({ handler }) { Task { await h(id) } } }
}

/// `PlaybackReporting`: sessions, `listened` accumulator, history rows, scrobbles, YouTube history (spec-server 5.5, 9.5, 10).
public actor PlaybackReporter: PlaybackReporting {
    static let minTrackSeconds = 30.0
    static let maxThresholdSeconds = 240.0
    static let sessionMaxAge = 6 * 3600
    static let youtubeRetryWindow = 24 * 3600
    static let scrobbleRetryWindow = 13 * 24 * 3600
    /// A second "recorded play" of the same video this soon (two sessions for one play: a reload, a recovery)
    /// doesn't ping YouTube's history again.
    static let youtubeDedupeSeconds = 90
    /// Pending YouTube history pings are retried at most this often (launch, foreground, background refresh).
    static let youtubeRetryInterval = 15 * 60

    struct Session {
        var track: Track
        var source: String
        var startedAt: Int
        var lastPos: Double
        var listened: Double = 0
        var recorded = false
    }

    let db: SQLiteDatabase
    let tracks: any TrackStore
    let scrobbler: ScrobbleHub
    let youtube: any YouTubeMusicAPI
    let youtubeAuth: any YouTubeAuthService
    let settings: any KeyValueStore
    let clock: any Clock
    let changes: ChangeBroadcaster
    public nonisolated let artHook = SpotifyArtHook()
    private var sessions: [String: Session] = [:]
    private var background: [Task<Void, Never>] = []
    private var lastYouTubePing: [String: Int] = [:]
    private var lastYouTubeRetry: Int?
    private var flushing: Set<String> = []

    public init(db: SQLiteDatabase, tracks: any TrackStore, scrobbler: ScrobbleHub, youtube: any YouTubeMusicAPI,
                youtubeAuth: any YouTubeAuthService, settings: any KeyValueStore, clock: any Clock, changes: ChangeBroadcaster) {
        self.db = db; self.tracks = tracks; self.scrobbler = scrobbler; self.youtube = youtube; self.youtubeAuth = youtubeAuth
        self.settings = settings; self.clock = clock; self.changes = changes
    }

    var activeProfile: ListenerProfile {
        settings.string(SettingsKey.profileActive).flatMap(ListenerProfile.init(rawValue:)) ?? .main
    }

    public func handle(_ event: PlaybackEvent) async {
        let ts = clock.unixNow()
        sessions = sessions.filter { ts - $0.value.startedAt < Self.sessionMaxAge }
        let isNew = sessions[event.sessionId] == nil
        var s = sessions[event.sessionId] ?? Session(track: event.track, source: event.source?.rawValue ?? "youtube", startedAt: ts, lastPos: event.position)
        if let src = event.source { s.source = src.rawValue }

        if isNew || event.event == .start {
            nowPlaying(event.track)
            if MediaID.isSpotifyId(event.track.videoId) { artHook.fire(event.track.videoId) }
        }

        // Only forward progress in small steps counts, so seeking never counts as listening.
        let delta = event.position - s.lastPos
        if delta > 0 && delta < 20 { s.listened += delta }
        s.lastPos = event.position

        var duration: Double? = event.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if duration == nil { duration = s.track.duration.map(Double.init) }
        let threshold = duration.flatMap { $0 >= Self.minTrackSeconds ? min($0 / 2, Self.maxThresholdSeconds) : nil }
        var record = false
        if !s.recorded, let th = threshold, s.listened >= th {
            s.recorded = true
            record = true
        }
        sessions[event.sessionId] = s
        if event.event == .end { sessions[event.sessionId] = nil }
        if record { await recordPlay(s) }
    }

    /// Global switch: main profile (Fresh start = no scrobbling at all) and the "Scrobble" pref.
    private var scrobblingAllowed: Bool { activeProfile == .main && (settings.bool(SettingsKey.scrobble) ?? true) }

    /// Sent to every enabled target; a failure on one never affects another (nothing is queued for now-playing).
    private func nowPlaying(_ track: Track) {
        guard scrobblingAllowed else { return }
        for t in scrobbler.enabledTargets {
            background.append(Task { do { try await t.nowPlaying(track) } catch { Log.warn("\(t.displayName) now playing: \(error)") } })
        }
    }

    private func recordPlay(_ s: Session) async {
        let vid = s.track.videoId
        tracks.upsert([s.track])
        let profile = activeProfile
        let fresh = profile == .fresh
        let scrobbleTargets = (!fresh && scrobblingAllowed) ? scrobbler.enabledTargets : []
        let wantScrobble = !scrobbleTargets.isEmpty
        var wantYT = false
        if !fresh, !MediaID.isLibraryOnlyId(vid), !MediaID.isDeferredId(vid), SourceList.youtubeEnabled(settings),
           settings.bool(SettingsKey.reportYoutube) ?? true {
            wantYT = await youtubeAuth.state().activeNow
            let now = clock.unixNow()
            if wantYT, let last = lastYouTubePing[vid], now - last < Self.youtubeDedupeSeconds {
                wantYT = false
            }
            if wantYT {
                lastYouTubePing = lastYouTubePing.filter { now - $0.value < Self.youtubeDedupeSeconds }
                lastYouTubePing[vid] = now
            }
        }
        guard (try? db.execute("INSERT INTO history(video_id, played_at, source, scrobbled, yt_reported, profile) VALUES(?1,?2,?3,?4,?5,?6)",
                               [vid, s.startedAt, s.source, wantScrobble ? 0 : 2, wantYT ? 0 : 2, profile.rawValue])) != nil else { return }
        let rowId = db.lastInsertRowID
        changes.publish(.scrobbled(videoId: vid))
        let youtube = self.youtube, db = self.db
        // Persist per target BEFORE any network call so nothing is lost offline.
        for t in scrobbleTargets {
            scrobbler.queue.enqueue(target: t.id, listen: ScrobbleListen(track: s.track, listenedAt: s.startedAt), historyId: rowId)
        }
        if wantScrobble || wantYT {
            background.append(Task {
                for t in scrobbleTargets { await self.flush(t) }
                if wantYT {
                    do {
                        try await RequestContext.$priority.withValue(.background) { try await youtube.addToHistory(videoId: vid) }
                        _ = try? db.execute("UPDATE history SET yt_reported=1 WHERE id=?1", [rowId])
                    } catch { Log.warn("youtube history report failed: \(error)") }
                }
                self.changes.publish(.history)
            })
        }
    }

    /// Waits for in-flight network reports (tests, background-task completion).
    public func drain() async {
        while !background.isEmpty {
            let tasks = background
            background.removeAll()
            for t in tasks { await t.value }
        }
    }

    // MARK: Retry (spec-server 10)

    public func retryPending() async {
        await retryYouTube()
        await retryScrobbles()
    }

    private func retryYouTube() async {
        guard SourceList.youtubeEnabled(settings), settings.bool(SettingsKey.reportYoutube) ?? true,
              activeProfile != .fresh, await youtubeAuth.state().activeNow else { return }
        let now = clock.unixNow()
        if let last = lastYouTubeRetry, now - last < Self.youtubeRetryInterval { return }
        lastYouTubeRetry = now
        let cutoff = clock.unixNow() - Self.youtubeRetryWindow
        let rows = (try? db.query("SELECT id, video_id FROM history WHERE yt_reported=0 AND played_at>?1 AND profile=?2 ORDER BY played_at LIMIT 10",
                                  [cutoff, activeProfile.rawValue])) ?? []
        for r in rows {
            guard let id = r[0].int, let vid = r[1].text else { continue }
            do {
                try await RequestContext.$priority.withValue(.background) { try await youtube.addToHistory(videoId: vid) }
                _ = try? db.execute("UPDATE history SET yt_reported=1 WHERE id=?1", [id])
            } catch { return }
        }
    }

    /// Sends the due queued listens of every enabled target (each with its own backoff). Plays received through server
    /// sync never reach here (they are not played on this device), and Fresh start / the global toggle disable it all.
    private func retryScrobbles() async {
        guard scrobblingAllowed else { return }
        let cutoff = clock.unixNow() - Self.scrobbleRetryWindow
        scrobbler.queue.purgeExpired(cutoff: cutoff)
        migrateLegacyPending(cutoff: cutoff)
        for t in scrobbler.enabledTargets { await flush(t) }
    }

    /// Plays recorded by older builds (`scrobbled=0`, no queue rows) are re-queued once for Last.fm.
    private func migrateLegacyPending(cutoff: Int) {
        guard let lf = scrobbler.target(ScrobbleTargetID.lastfm), scrobbler.isEnabled(lf) else { return }
        let rows = (try? db.query("""
            SELECT id, video_id, played_at FROM history WHERE scrobbled=0 AND played_at>?1 AND profile='main'
              AND NOT EXISTS (SELECT 1 FROM scrobble_queue q WHERE q.history_id = history.id) ORDER BY played_at LIMIT 200
            """, [cutoff])) ?? []
        for r in rows {
            guard let id = r[0].int, let vid = r[1].text, let at = r[2].int, let track = tracks.track(vid) else { continue }
            scrobbler.queue.enqueue(target: lf.id, listen: ScrobbleListen(track: track, listenedAt: Int(at)), historyId: id)
        }
    }

    /// Drains one target's queue in batches. Stops at the first failure (the rows back off); a rejected batch is split
    /// so one bad listen cannot block the rest. Never touches another target.
    func flush(_ t: any ScrobbleTarget) async {
        guard !flushing.contains(t.id) else { return }
        flushing.insert(t.id)
        defer { flushing.remove(t.id) }
        let queue = scrobbler.queue
        for _ in 0..<20 {
            guard scrobbler.isEnabled(t), scrobblingAllowed else { return }
            let cutoff = clock.unixNow() - Self.scrobbleRetryWindow
            let rows = queue.due(target: t.id, limit: min(t.maxBatch, 50), cutoff: cutoff)
            if rows.isEmpty { return }
            if await send(rows, to: t) == false { return }
        }
    }

    /// true = delivered or dropped, false = retry later (rows already rescheduled).
    private func send(_ rows: [ScrobbleQueue.Row], to t: any ScrobbleTarget) async -> Bool {
        let queue = scrobbler.queue
        do {
            try await t.scrobble(rows.map(\.listen))
            queue.delete(rows.map(\.id))
            for r in rows { if let h = r.historyId { _ = try? db.execute("UPDATE history SET scrobbled=1 WHERE id=?1", [h]) } }
            changes.publish(.history)
            return true
        } catch let e as ScrobbleError {
            switch e {
            case .retry(let after, let m):
                Log.warn("\(t.displayName) scrobble failed (will retry): \(m)")
                queue.fail(rows, retryAfter: after)
                return false
            case .rejected(let m):
                if rows.count > 1 {
                    for r in rows { if await send([r], to: t) == false { return false } }
                    return true
                }
                Log.warn("\(t.displayName) rejected a scrobble, dropping it: \(m)")
                queue.delete(rows.map(\.id))
                for r in rows { if let h = r.historyId, !queue.hasRows(historyId: h) { _ = try? db.execute("UPDATE history SET scrobbled=2 WHERE id=?1 AND scrobbled=0", [h]) } }
                return true
            }
        } catch {
            Log.warn("\(t.displayName) scrobble failed (will retry): \(error)")
            queue.fail(rows, retryAfter: nil)
            return false
        }
    }
}
