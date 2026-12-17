import Foundation
import YTPCore

/// `LibraryService` (spec-server 1.4, 6.1).
public final class LibraryManager: LibraryService, Sendable {
    let db: SQLiteDatabase
    let tracks: any TrackStore
    let lastfm: LastFmClient
    let scrobble: ScrobbleHub?
    let settings: any KeyValueStore
    let deferred: DeferredResolver
    let clock: any Clock
    let changes: ChangeBroadcaster

    init(db: SQLiteDatabase, tracks: any TrackStore, lastfm: LastFmClient, scrobble: ScrobbleHub? = nil,
         settings: any KeyValueStore, deferred: DeferredResolver, clock: any Clock, changes: ChangeBroadcaster) {
        self.db = db; self.tracks = tracks; self.lastfm = lastfm; self.scrobble = scrobble; self.settings = settings
        self.deferred = deferred; self.clock = clock; self.changes = changes
    }

    public func likedIDs() async -> Set<String> {
        Set(((try? db.query("SELECT DISTINCT video_id FROM liked WHERE video_id IS NOT NULL")) ?? []).compactMap { $0[0].text })
    }

    public func liked(_ filter: LikedFilter) async throws -> [LikedEntry] {
        let like = filter.query.map { "%\($0.trimmingCharacters(in: .whitespacesAndNewlines))%" } ?? "%"
        let rows = try db.query("""
            SELECT l.id, l.provider, l.title, l.artist, l.album, l.status, t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
            FROM liked l LEFT JOIN tracks t ON t.video_id = l.video_id
            WHERE (?1 IS NULL OR l.provider = ?1)
              AND (?2 IS NULL OR l.status = ?2 OR (?2 = 'unmatched' AND l.status = 'error'))
              AND (l.title LIKE ?3 OR l.artist LIKE ?3)
            ORDER BY l.added_at DESC, l.id DESC LIMIT 5000
            """, [filter.provider, filter.status?.rawValue, like])
        return rows.map { r in
            LikedEntry(id: Int(r[0].int ?? 0), provider: r[1].text ?? "", title: r[2].text ?? "", artist: r[3].text ?? "", album: r[4].text,
                       status: LikedEntry.Status(rawValue: r[5].text ?? "") ?? .unmatched, track: TrackRepository.track(from: r, offset: 6))
        }
    }

    func inLibrary(_ videoId: String) -> Bool {
        ((try? db.queryOne("SELECT EXISTS(SELECT 1 FROM liked WHERE video_id=?1)", [videoId]))?[0].int ?? 0) == 1
    }

    public func likedState(videoId: String) async -> LikedState {
        let inLib = inLibrary(videoId)
        var loved: Bool?
        if let t = tracks.track(videoId) {
            if lastfm.hasSession && (settings.bool(SettingsKey.loveOnLastfm) ?? true) {
                loved = await lastfm.isLoved(t)
            } else if let targets = scrobble?.loveTargets, !targets.isEmpty {
                for target in targets {
                    if let l = await target.isLoved(t) { loved = l; break }
                }
            }
        }
        return LikedState(inLibrary: inLib, lastfmLoved: loved)
    }

    func addToLibrary(_ t: Track) {
        tracks.upsert([t])
        _ = try? db.execute("""
            INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at)
            VALUES('local',?1,?2,?3,?4,?5,?1,'matched',?6) ON CONFLICT(provider,provider_id) DO NOTHING
            """, [t.videoId, t.title, t.artist, t.album, t.duration, clock.unixNow()])
    }

    public func setLiked(_ track: Track, liked: Bool) async throws -> LikedState {
        if liked { addToLibrary(track) } else { _ = try? db.execute("DELETE FROM liked WHERE video_id=?1", [track.videoId]) }
        let profile = settings.string(SettingsKey.profileActive).flatMap(ListenerProfile.init(rawValue:)) ?? .main
        var loved: Bool?
        if profile == .main {
            let targets: [any ScrobbleTarget]
            if let scrobble {
                targets = scrobble.loveTargets
            } else if lastfm.hasSession && (settings.bool(SettingsKey.loveOnLastfm) ?? true) {
                targets = [LastFmTarget(client: lastfm)]
            } else {
                targets = []
            }
            if !targets.isEmpty {
                await withTaskGroup(of: Bool.self) { group in
                    for t in targets {
                        group.addTask {
                            do {
                                try await t.setLoved(track, loved: liked)
                                return true
                            } catch {
                                Log.warn("\(t.displayName) love/unlove failed: \(error)")
                                return false
                            }
                        }
                    }
                    for await ok in group where ok { loved = liked }
                }
            }
        }
        changes.publish(.liked)
        return LikedState(inLibrary: inLibrary(track.videoId), lastfmLoved: loved)
    }

    public func removeEntry(id: Int) async throws {
        _ = try db.execute("DELETE FROM liked WHERE id=?1", [id])
        changes.publish(.liked)
    }

    public func matchEntry(id: Int, to track: Track) async throws {
        tracks.upsert([track])
        _ = try db.execute("UPDATE liked SET video_id=?1, status='manual' WHERE id=?2", [track.videoId, id])
        guard let r = try db.queryOne("SELECT artist, title FROM liked WHERE id=?1", [id]), let artist = r[0].text, let title = r[1].text else {
            throw YTPError.notFound("not found")
        }
        deferred.remember(artist: artist, title: title, videoId: track.videoId)
        changes.publish(.liked)
    }
}
