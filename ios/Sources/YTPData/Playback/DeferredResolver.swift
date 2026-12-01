import Foundation
import YTPCore

/// `DeferredResolving` (spec-server 6.8, services/resolver.rs): artist/title -> YouTube track with `lookup_cache`,
/// remembered manual choices, per-song video overrides.
public final class DeferredResolver: DeferredResolving, Sendable {
    static let negativeTTL = 7 * 86400
    static let youtubeOffMessage = "YouTube is turned off in Settings → Audio sources"

    let db: SQLiteDatabase
    let youtube: any YouTubeMusicAPI
    let tracks: any TrackStore
    let settings: any KeyValueStore
    let clock: any Clock
    let libraries: LibraryHub

    init(db: SQLiteDatabase, youtube: any YouTubeMusicAPI, tracks: any TrackStore, settings: any KeyValueStore, clock: any Clock, libraries: LibraryHub) {
        self.db = db; self.youtube = youtube; self.tracks = tracks; self.settings = settings; self.clock = clock; self.libraries = libraries
    }

    var youtubeEnabled: Bool { SourceList.youtubeEnabled(settings) }

    static func key(_ artist: String, _ title: String) -> String { "\(Matching.primaryArtist(artist))|\(Matching.normalize(title))" }

    // MARK: lookup_cache

    /// Stores a manual choice so future imports of the same song use it.
    public func remember(artist: String, title: String, videoId: String) {
        _ = try? db.execute("INSERT OR REPLACE INTO lookup_cache(key, video_id, created_at) VALUES(?1,?2,?3)",
                            [Self.key(artist, title), videoId, clock.unixNow()])
    }

    /// `nil` never looked up, `.some(nil)` looked up and nothing found, `.some(id)` matched.
    public func remembered(artist: String, title: String) -> String?? {
        guard let r = try? db.queryOne("SELECT video_id FROM lookup_cache WHERE key=?1", [Self.key(artist, title)]) else { return nil }
        return .some(r[0].text)
    }

    // MARK: overrides

    public func videoOverride(_ videoId: String) -> String? {
        (try? db.queryOne("SELECT target_id FROM video_overrides WHERE video_id=?1", [videoId]))?[0].text
    }

    /// Plays a YouTube song from another video; nil (or its own id) goes back to its own.
    public func setVideoOverride(_ videoId: String, target: String?) {
        if let t = target, t != videoId {
            _ = try? db.execute("INSERT OR REPLACE INTO video_overrides(video_id, target_id, at) VALUES(?1,?2,?3)", [videoId, t, clock.unixNow()])
        } else {
            _ = try? db.execute("DELETE FROM video_overrides WHERE video_id=?1", [videoId])
        }
    }

    // MARK: DeferredResolving

    public func youtubeVideoID(for videoId: String) async throws -> String? {
        if MediaID.isLibraryOnlyId(videoId) { return nil }
        if !MediaID.isDeferredId(videoId) {
            return videoOverride(videoId) ?? (MediaID.isYouTubeId(videoId) ? videoId : nil)
        }
        return try await deferredYouTubeID(videoId)
    }

    /// The YouTube video a deferred song plays from, looked up on first need and remembered.
    func deferredYouTubeID(_ videoId: String) async throws -> String? {
        guard youtubeEnabled else { return nil }
        guard var t = tracks.track(videoId) else { throw YTPError.notFound("unknown song") }
        let found = try await resolve(artist: t.artist, title: t.title, duration: t.duration, force: false)
        if let f = found, MediaID.isSongId(videoId) || MediaID.isLocalId(videoId) {
            if t.thumbnail == nil, f.thumbnail != nil {
                t.thumbnail = f.thumbnail
                tracks.upsert([t])
            }
            _ = try? db.execute("UPDATE liked SET status='matched' WHERE video_id=?1 AND status='deferred'", [videoId])
        }
        return found?.videoId
    }

    public func resolve(artist: String, title: String, duration: Int?, force: Bool) async throws -> Track? {
        let key = Self.key(artist, title)
        if let r = try? db.queryOne("SELECT video_id, created_at FROM lookup_cache WHERE key=?1", [key]) {
            if let vid = r[0].text {
                if let t = tracks.track(vid) { return t }
            } else if !force, clock.unixNow() - Int(r[1].int ?? 0) < Self.negativeTTL {
                return nil
            }
        }
        guard youtubeEnabled else { throw YTPError.notConfigured(Self.youtubeOffMessage) }

        func pick(_ results: [Track], threshold: Double) -> Track? {
            var best: (Double, Track)?
            for t in results {
                let s = Matching.score(wantTitle: title, wantArtist: artist, wantDuration: duration, candTitle: t.title, candArtist: t.artist, candDuration: t.duration)
                if best == nil || s >= best!.0 { best = (s, t) }
            }
            return best.flatMap { $0.0 >= threshold ? $0.1 : nil }
        }
        let q = "\(artist) \(title)"
        var best = pick(try await youtube.searchSongs(q, limit: 8), threshold: Matching.resolverThreshold)
        if best == nil {
            let simple = "\(Matching.primaryArtist(artist)) \(Matching.normalize(title))"
            if simple.trimmingCharacters(in: .whitespaces) != q.lowercased().trimmingCharacters(in: .whitespaces) {
                best = pick(try await youtube.searchSongs(simple, limit: 8), threshold: Matching.resolverThreshold)
            }
        }
        if best == nil {
            best = pick(try await youtube.searchVideos(q, limit: 10), threshold: Matching.videoThreshold)
        }
        if let b = best { tracks.upsert([b]) }
        _ = try? db.execute("INSERT OR REPLACE INTO lookup_cache(key, video_id, created_at) VALUES(?1,?2,?3)", [key, best?.videoId, clock.unixNow()])
        return best
    }

    /// A song from an import: its YouTube match, or with YouTube off its copy in the libraries (source-only id).
    public func resolveSong(artist: String, title: String, album: String?, duration: Int?, force: Bool) async throws -> Track? {
        if youtubeEnabled { return try await resolve(artist: artist, title: title, duration: duration, force: force) }
        let want = Track(videoId: Matching.songId(artist: artist, title: title), title: title, artist: artist, album: album, duration: duration)
        return await libraries.bestMatch(want)
    }
}
