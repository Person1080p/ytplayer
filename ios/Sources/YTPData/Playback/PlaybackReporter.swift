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
    let lastfm: LastFmClient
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

    public init(db: SQLiteDatabase, tracks: any TrackStore, lastfm: LastFmClient, youtube: any YouTubeMusicAPI,
                youtubeAuth: any YouTubeAuthService, settings: any KeyValueStore, clock: any Clock, changes: ChangeBroadcaster) {
        self.db = db; self.tracks = tracks; self.lastfm = lastfm; self.youtube = youtube; self.youtubeAuth = youtubeAuth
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

    private func nowPlaying(_ track: Track) {
        guard activeProfile == .main, lastfm.hasSession, settings.bool(SettingsKey.scrobble) ?? true else { return }
        let lastfm = self.lastfm
        background.append(Task { do { try await lastfm.updateNowPlaying(track) } catch { Log.warn("last.fm now playing: \(error)") } })
    }

    private func recordPlay(_ s: Session) async {
        let vid = s.track.videoId
        tracks.upsert([s.track])
        let profile = activeProfile
        let fresh = profile == .fresh
        let wantScrobble = !fresh && lastfm.hasSession && (settings.bool(SettingsKey.scrobble) ?? true)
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
        let lastfm = self.lastfm, youtube = self.youtube, db = self.db
        let track = s.track, startedAt = s.startedAt
        if wantScrobble || wantYT {
            background.append(Task {
                if wantScrobble {
                    do {
                        try await lastfm.scrobble(track, startedAt: startedAt)
                        _ = try? db.execute("UPDATE history SET scrobbled=1 WHERE id=?1", [rowId])
                    } catch { Log.warn("scrobble failed (will retry): \(error)") }
                }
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

    private func retryScrobbles() async {
        guard lastfm.hasSession else { return }
        let cutoff = clock.unixNow() - Self.scrobbleRetryWindow
        let rows = (try? db.query("SELECT id, video_id, played_at FROM history WHERE scrobbled=0 AND played_at>?1 ORDER BY played_at LIMIT 50", [cutoff])) ?? []
        for r in rows {
            guard let id = r[0].int, let vid = r[1].text, let at = r[2].int else { continue }
            guard let track = tracks.track(vid) else { continue }
            do {
                try await lastfm.scrobble(track, startedAt: Int(at))
                _ = try? db.execute("UPDATE history SET scrobbled=1 WHERE id=?1", [id])
            } catch { break }
        }
    }
}
