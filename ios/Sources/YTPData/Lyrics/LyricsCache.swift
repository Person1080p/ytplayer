import Foundation
import YTPCore

/// Per-track lyrics cache in SQLite (`lyrics_cache`), with a negative cache for "no lyrics".
/// Found lyrics are kept 90 days; "none" 3 days (LRCLIB gains songs over time); `yt_tried` records whether the
/// YouTube Music fallback was already asked, so opening the lyrics view later can still try it once.
public final class LyricsCache: Sendable {
    public struct Entry: Sendable, Equatable {
        public var lyrics: Lyrics?
        public var youtubeTried: Bool
    }

    public static let foundTTL = 90 * 86_400
    public static let missTTL = 3 * 86_400

    private let db: SQLiteDatabase
    private let clock: any Clock

    public init(db: SQLiteDatabase, clock: any Clock) {
        self.db = db
        self.clock = clock
        _ = try? db.execute("""
            CREATE TABLE IF NOT EXISTS lyrics_cache (
              video_id TEXT PRIMARY KEY, json TEXT, yt_tried INTEGER NOT NULL DEFAULT 0, expires_at INTEGER NOT NULL)
            """)
    }

    public func entry(_ videoId: String) -> Entry? {
        guard let row = try? db.queryOne("SELECT json, yt_tried, expires_at FROM lyrics_cache WHERE video_id = ?", [videoId]),
              (row[2].int ?? 0) > Int64(clock.unixNow()) else { return nil }
        let lyrics = row[0].text.flatMap { try? JSONDecoder().decode(Lyrics.self, from: Data($0.utf8)) }
        return Entry(lyrics: lyrics, youtubeTried: (row[1].int ?? 0) != 0)
    }

    public func storeFound(_ videoId: String, _ lyrics: Lyrics) {
        guard let data = try? JSONEncoder().encode(lyrics) else { return }
        put(videoId, json: String(decoding: data, as: UTF8.self), tried: false, ttl: Self.foundTTL)
    }

    public func storeMiss(_ videoId: String, youtubeTried: Bool) {
        put(videoId, json: nil, tried: youtubeTried, ttl: Self.missTTL)
    }

    public func remove(_ videoId: String) { _ = try? db.execute("DELETE FROM lyrics_cache WHERE video_id = ?", [videoId]) }

    public func purge() { _ = try? db.execute("DELETE FROM lyrics_cache WHERE expires_at <= ?", [clock.unixNow()]) }

    private func put(_ id: String, json: String?, tried: Bool, ttl: Int) {
        _ = try? db.execute("INSERT OR REPLACE INTO lyrics_cache(video_id, json, yt_tried, expires_at) VALUES(?,?,?,?)",
                            [id, json, tried, clock.unixNow() + ttl])
    }
}

/// The lyrics service the UI talks to: cache -> LRCLIB -> (only on request) YouTube Music.
public actor LyricsService {
    private let primary: any LyricsProvider
    private let fallback: (any LyricsProvider)?
    private let cache: LyricsCache
    private var inflight: [String: Task<LyricsResult, Never>] = [:]

    public init(primary: any LyricsProvider, fallback: (any LyricsProvider)?, cache: LyricsCache) {
        self.primary = primary; self.fallback = fallback; self.cache = cache
    }

    public init(db: SQLiteDatabase, http: any HTTPTransport, youtube: any YouTubeMusicAPI, clock: any Clock) {
        self.init(primary: LRCLibProvider(http: http), fallback: YouTubeLyricsProvider(youtube: youtube),
                  cache: LyricsCache(db: db, clock: clock))
    }

    /// Cached answer only (no network): what a screen can show immediately.
    public nonisolated func cached(_ track: Track) -> LyricsResult? {
        guard let e = cache.entry(track.videoId) else { return nil }
        return e.lyrics.map(LyricsResult.found) ?? .notFound
    }

    /// `allowYouTube` is true only while the lyrics view is open (docs/YOUTUBE-BUDGET.md); prefetch passes false.
    public func lyrics(for track: Track, allowYouTube: Bool) async -> LyricsResult {
        let id = track.videoId
        let key = id + (allowYouTube ? "|yt" : "")
        if let t = inflight[key] { return await t.value }
        let task = Task { await self.resolve(track, allowYouTube: allowYouTube) }
        inflight[key] = task
        let r = await task.value
        inflight[key] = nil
        return r
    }

    private func resolve(_ track: Track, allowYouTube: Bool) async -> LyricsResult {
        let id = track.videoId
        let q = LyricsQuery(track: track)
        let entry = cache.entry(id)
        if let l = entry?.lyrics { return .found(l) }
        var ytTried = entry?.youtubeTried ?? false
        var offline = false
        if entry == nil {
            do {
                if let l = try await primary.lyrics(for: q) { cache.storeFound(id, l); return .found(l) }
            } catch is CancellationError { return .offline } catch { offline = true }
        }
        if allowYouTube, !ytTried, !offline, let fallback {
            do {
                if let l = try await fallback.lyrics(for: q) { cache.storeFound(id, l); return .found(l) }
                ytTried = true
            } catch is CancellationError { return .offline } catch { offline = true }
        }
        if offline { return .offline }
        cache.storeMiss(id, youtubeTried: ytTried)
        return .notFound
    }
}
