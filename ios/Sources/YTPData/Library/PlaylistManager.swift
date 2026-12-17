import Foundation
import YTPCore

/// `PlaylistService`: local, linked (YouTube) and Spotify playlists (spec-server 1.3, 7.8).
public final class PlaylistManager: PlaylistService, @unchecked Sendable {
    let db: SQLiteDatabase
    let tracks: any TrackStore
    let http: any HTTPTransport
    let clock: any Clock
    let changes: ChangeBroadcaster
    let queue: any QueueService
    let scrobble: ScrobbleHub?
    private let lock = NSLock()
    private var artAsked = Set<String>()

    public init(db: SQLiteDatabase, tracks: any TrackStore, http: any HTTPTransport, clock: any Clock,
                changes: ChangeBroadcaster, queue: any QueueService, scrobble: ScrobbleHub? = nil) {
        self.db = db; self.tracks = tracks; self.http = http; self.clock = clock
        self.changes = changes; self.queue = queue; self.scrobble = scrobble
    }

    // MARK: Local playlists

    public func list() async throws -> [PlaylistSummary] {
        try db.query("""
            SELECT p.id, p.name, p.updated_at,
              (SELECT COUNT(*) FROM playlist_items i WHERE i.playlist_id=p.id),
              (SELECT t.thumbnail FROM playlist_items i JOIN tracks t ON t.video_id=i.video_id WHERE i.playlist_id=p.id ORDER BY i.pos LIMIT 1)
            FROM playlists p ORDER BY p.updated_at DESC, p.id DESC
            """).map { PlaylistSummary(id: Int($0[0].int ?? 0), name: $0[1].text ?? "", count: Int($0[3].int ?? 0), updatedAt: Int($0[2].int ?? 0), thumbnail: $0[4].text) }
    }

    public func playlist(id: Int) async throws -> Playlist {
        guard let r = try db.queryOne("SELECT name FROM playlists WHERE id=?1", [id]), let name = r[0].text else { throw YTPError.notFound("not found") }
        let rows = try db.query("""
            SELECT t.video_id,t.title,t.artist,t.album,t.duration,t.thumbnail FROM playlist_items i JOIN tracks t ON t.video_id=i.video_id
            WHERE i.playlist_id=?1 ORDER BY i.pos
            """, [id])
        return Playlist(id: id, name: name, tracks: rows.compactMap { TrackRepository.track(from: $0) })
    }

    public func create(name: String, tracks list: [Track]) async throws -> Playlist {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { throw YTPError.badRequest("name required") }
        tracks.upsert(list)
        let now = clock.unixNow()
        let id: Int = try db.transaction {
            try db.execute("INSERT INTO playlists(name, created_at, updated_at) VALUES(?1,?2,?2)", [n, now])
            let id = Int(db.lastInsertRowID)
            for (i, t) in list.enumerated() { try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", [id, i, t.videoId]) }
            return id
        }
        changes.publish(.playlists)
        return Playlist(id: id, name: n, tracks: list)
    }

    private func touch(_ id: Int) throws {
        guard try db.queryOne("SELECT 1 FROM playlists WHERE id=?1", [id]) != nil else { throw YTPError.notFound("not found") }
        try db.execute("UPDATE playlists SET updated_at=?1 WHERE id=?2", [clock.unixNow(), id])
    }

    public func rename(id: Int, to name: String) async throws -> Playlist {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { try db.execute("UPDATE playlists SET name=?1 WHERE id=?2", [n, id]) }
        try touch(id)
        changes.publish(.playlists)
        return try await playlist(id: id)
    }

    public func setTracks(id: Int, _ list: [Track]) async throws -> Playlist {
        tracks.upsert(list)
        try db.transaction {
            try db.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [id])
            for (i, t) in list.enumerated() { try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", [id, i, t.videoId]) }
        }
        try touch(id)
        changes.publish(.playlists)
        return try await playlist(id: id)
    }

    public func append(id: Int, _ list: [Track]) async throws -> Playlist {
        tracks.upsert(list)
        try db.transaction {
            let start = Int(try db.queryOne("SELECT COALESCE(MAX(pos)+1,0) FROM playlist_items WHERE playlist_id=?1", [id])?[0].int ?? 0)
            for (i, t) in list.enumerated() { try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", [id, start + i, t.videoId]) }
        }
        try touch(id)
        changes.publish(.playlists)
        return try await playlist(id: id)
    }

    public func delete(id: Int) async throws {
        try db.transaction {
            try db.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [id])
            try db.execute("DELETE FROM playlists WHERE id=?1", [id])
        }
        changes.publish(.playlists)
    }

    // MARK: Linked playlists

    public func linked() async throws -> [LinkedPlaylist] {
        try db.query("SELECT id, title, subtitle, thumbnail, added_at FROM linked_playlists ORDER BY added_at DESC").map {
            LinkedPlaylist(id: $0[0].text ?? "", title: $0[1].text ?? "", subtitle: $0[2].text, thumbnail: $0[3].text, addedAt: Int($0[4].int ?? 0))
        }
    }

    public func isLinked(id: String) async -> Bool {
        ((try? db.queryOne("SELECT 1 FROM linked_playlists WHERE id=?1", [id])) ?? nil) != nil
    }

    public func link(_ p: LinkedPlaylist) async throws -> LinkedPlaylist {
        let ok = !p.id.isEmpty && p.id.utf8.count <= 128 && p.id.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F
        }
        if !ok { throw YTPError.badRequest("invalid playlist id") }
        let title = p.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Playlist"
        let now = clock.unixNow()
        try db.execute("""
            INSERT INTO linked_playlists(id, title, subtitle, thumbnail, added_at) VALUES(?1,?2,?3,?4,?5)
            ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail
            """, [p.id, title, p.subtitle, p.thumbnail, now])
        changes.publish(.linkedPlaylists)
        return (try await linked()).first { $0.id == p.id } ?? LinkedPlaylist(id: p.id, title: title, subtitle: p.subtitle, thumbnail: p.thumbnail, addedAt: now)
    }

    public func unlink(id: String) async throws {
        try db.execute("DELETE FROM linked_playlists WHERE id=?1", [id])
        changes.publish(.linkedPlaylists)
    }

    // MARK: Spotify

    func stored(_ id: String) -> SpotifyPlaylist? {
        guard let r = try? db.queryOne("SELECT data FROM spotify_playlists WHERE id=?1", [id]), let j = r[0].text else { return nil }
        return try? JSONDecoder().decode(SpotifyPlaylist.self, from: Data(j.utf8))
    }

    func store(_ p: SpotifyPlaylist) throws {
        tracks.upsert(p.tracks)
        let json = String(decoding: try JSONEncoder().encode(p), as: UTF8.self)
        try db.execute("""
            INSERT INTO spotify_playlists(id, name, owner, thumbnail, count, data, synced_at, added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?7)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name, owner=excluded.owner, thumbnail=excluded.thumbnail,
              count=excluded.count, data=excluded.data, synced_at=excluded.synced_at
            """, [p.id, p.name, p.owner, p.thumbnail, p.tracks.count, json, p.syncedAt])
        changes.publish(.spotifyPlaylists)
    }

    private func saveJSON(_ p: SpotifyPlaylist) {
        guard let d = try? JSONEncoder().encode(p) else { return }
        _ = try? db.execute("UPDATE spotify_playlists SET data=?2 WHERE id=?1", [p.id, String(decoding: d, as: UTF8.self)])
    }

    func fetchEmbed(_ id: String) async throws -> SpotifyPlaylist {
        guard let url = URL(string: "https://open.spotify.com/embed/playlist/\(id)") else { throw YTPError.badRequest("bad id") }
        let res = try await http.send(HTTPRequest(method: .get, url: url, headers: ["user-agent": Spotify.userAgent, "accept-language": "en"], timeout: 20))
        guard res.isSuccess else { throw YTPError.notFound("Spotify didn't find that playlist (is it public?)") }
        return try Spotify.parseEmbed(html: res.text, id: id, now: clock.unixNow())
    }

    func applyKnownArt(_ p: inout SpotifyPlaylist, old: SpotifyPlaylist?) {
        var known: [String: String] = [:]
        for r in (try? db.query("SELECT track_id, url FROM spotify_art")) ?? [] { if let t = r[0].text, let u = r[1].text { known[t] = u } }
        if let o = old {
            for t in o.tracks {
                if let tid = Spotify.trackID(t.videoId), let art = t.thumbnail, art != o.thumbnail, known[tid] == nil { known[tid] = art }
            }
        }
        for i in p.tracks.indices {
            if let tid = Spotify.trackID(p.tracks[i].videoId), let art = known[tid] { p.tracks[i].thumbnail = art }
        }
    }

    public func spotifyPlaylists() async throws -> [SpotifySummary] {
        try db.query("SELECT id, name, owner, thumbnail, count, synced_at FROM spotify_playlists ORDER BY added_at DESC, rowid DESC").map {
            SpotifySummary(id: $0[0].text ?? "", name: $0[1].text ?? "", owner: $0[2].text, thumbnail: $0[3].text, count: Int($0[4].int ?? 0), syncedAt: Int($0[5].int ?? 0))
        }
    }

    public func importSpotify(url: String) async throws -> SpotifyPlaylist {
        guard let id = Spotify.playlistID(url) else { throw YTPError.badRequest("That isn't a Spotify playlist link (open.spotify.com/playlist/...)") }
        let old = stored(id)
        var p = Spotify.withExport(try await fetchEmbed(id), old: old, now: clock.unixNow())
        applyKnownArt(&p, old: old)
        try store(p)
        return p
    }

    public func spotifyPlaylist(id: String, refresh: Bool) async throws -> SpotifyPlaylist {
        guard let old = stored(id) else { throw YTPError.notFound("not found") }
        let now = clock.unixNow()
        if !refresh && now - old.syncedAt < Spotify.resyncAfter { return old }
        do {
            var p = Spotify.withExport(try await fetchEmbed(id), old: old, now: now)
            applyKnownArt(&p, old: old)
            try store(p)
            return p
        } catch {
            if case .cancelled = YTPError.wrap(error) { throw error }
            var o = old
            o.note = "Couldn't resync with Spotify (\(YTPError.wrap(error).message)); showing the list from the last sync."
            return o
        }
    }

    public func removeSpotify(id: String) async throws {
        try db.execute("DELETE FROM spotify_playlists WHERE id=?1", [id])
        changes.publish(.spotifyPlaylists)
    }

    public func applySpotifyExport(id: String, csv: String) async throws -> SpotifyPlaylist {
        guard let old = stored(id) else { throw YTPError.badRequest("Import the playlist's link first") }
        var list = try Spotify.parseExportify(csv)
        if !old.tracks.isEmpty {
            let have = Set(old.tracks.map(\.videoId))
            if !list.contains(where: { have.contains($0.videoId) }) {
                throw YTPError.badRequest("That file is from a different playlist (none of its songs are in “\(old.name)”)")
            }
        }
        try db.transaction {
            for t in list { if let tid = Spotify.trackID(t.videoId), let u = t.thumbnail { try db.execute("INSERT OR REPLACE INTO spotify_art(track_id, url) VALUES(?1,?2)", [tid, u]) } }
        }
        for i in list.indices where list[i].thumbnail == nil { list[i].thumbnail = old.thumbnail }
        var p = old
        let now = clock.unixNow()
        p.tracks = list; p.source = .export; p.syncedAt = now; p.note = nil; p.exportAt = now
        try store(p)
        return p
    }

    // MARK: Album art on first play

    /// A Spotify song is playing: look up its album art once per process and show it in the queue, stored playlists and details.
    public func artOnPlay(videoId: String) async {
        guard let tid = Spotify.trackID(videoId) else { return }
        guard lock.withLock({ artAsked.insert(tid).inserted }) else { return }
        do { try await fillArt(videoId: videoId, tid: tid) } catch { _ = lock.withLock { artAsked.remove(tid) } }
    }

    private func fillArt(videoId: String, tid: String) async throws {
        var art = (try db.queryOne("SELECT url FROM spotify_art WHERE track_id=?1", [tid]))?[0].text
        if art == nil {
            guard let url = URLEncoding.url("https://open.spotify.com/oembed", query: [("url", "https://open.spotify.com/track/\(tid)")]) else { return }
            let res = try await http.send(HTTPRequest(method: .get, url: url, headers: ["user-agent": Spotify.userAgent], timeout: 8))
            guard res.isSuccess, let a = try JSONValue.parse(res.body)["thumbnail_url"]?.stringValue else { throw YTPError.unavailable("no art from Spotify") }
            try db.execute("INSERT OR REPLACE INTO spotify_art(track_id, url) VALUES(?1,?2)", [tid, a])
            art = a
        }
        guard let art else { return }
        if var t = tracks.track(videoId), t.thumbnail != art { t.thumbnail = art; tracks.upsert([t]) }
        for s in try await spotifyPlaylists() {
            guard var p = stored(s.id) else { continue }
            var changed = false
            for i in p.tracks.indices where p.tracks[i].videoId == videoId { changed = changed || p.tracks[i].thumbnail != art; p.tracks[i].thumbnail = art }
            if changed { saveJSON(p) }
        }
        await queue.updateTrackArt(videoId: videoId, thumbnail: art)
    }

    // MARK: Scrobble-service playlists (ListenBrainz, Libre.fm, Last.fm, Custom server)

    public func scrobblePlaylists() async throws -> [ScrobblePlaylistSummary] {
        try db.query("SELECT id, service, remote_id, name, creator, thumbnail, count, synced_at FROM scrobble_playlists ORDER BY added_at DESC").map {
            ScrobblePlaylistSummary(id: $0[0].text ?? "", serviceId: $0[1].text ?? "", remoteId: $0[2].text ?? "",
                                    name: $0[3].text ?? "", creator: $0[4].text, thumbnail: $0[5].text,
                                    count: Int($0[6].int ?? 0), syncedAt: Int($0[7].int ?? 0))
        }
    }

    public func browseScrobblePlaylists(serviceId: String) async throws -> [ScrobbleRemotePlaylist] {
        guard let target = scrobble?.target(serviceId) else {
            throw YTPError.notConfigured("\(ScrobbleTargetID.displayName(serviceId)) is not available")
        }
        return try await target.listPlaylists()
    }

    public func importScrobblePlaylist(serviceId: String, remoteId: String) async throws -> ScrobblePlaylist {
        guard let target = scrobble?.target(serviceId) else {
            throw YTPError.notConfigured("\(ScrobbleTargetID.displayName(serviceId)) is not available")
        }
        let fetched = try await target.fetchPlaylist(remoteId: remoteId)
        guard !fetched.tracks.isEmpty else {
            throw YTPError.notFound("No tracks found in “\(fetched.title)”")
        }
        let p = makeScrobblePlaylist(serviceId: serviceId, remoteId: remoteId, fetched: fetched)
        try storeScrobblePlaylist(p)
        return p
    }

    public func importListenBrainzPlaylistURL(_ urlOrId: String, serviceId: String) async throws -> ScrobblePlaylist {
        guard let mbid = ListenBrainzTarget.playlistMBID(from: urlOrId) else {
            throw YTPError.badRequest("That doesn't look like a ListenBrainz playlist link or UUID")
        }
        let target: ListenBrainzTarget? = serviceId == ScrobbleTargetID.custom ? scrobble?.custom : scrobble?.listenBrainz
        guard let target else { throw YTPError.notConfigured("ListenBrainz is not available") }
        let fetched = try await target.fetchJSPFPlaylist(mbid: mbid)
        guard !fetched.tracks.isEmpty else {
            throw YTPError.notFound("That playlist has no tracks")
        }
        let p = makeScrobblePlaylist(serviceId: target.id, remoteId: mbid, fetched: fetched)
        try storeScrobblePlaylist(p)
        return p
    }

    public func scrobblePlaylist(id: String, refresh: Bool) async throws -> ScrobblePlaylist {
        guard let old = storedScrobblePlaylist(id) else { throw YTPError.notFound("not found") }
        let stale = clock.unixNow() - old.syncedAt > 3600
        if !refresh && !stale { return old }
        guard let target = scrobble?.target(old.serviceId) else { return old }
        do {
            let fetched = try await target.fetchPlaylist(remoteId: old.remoteId)
            guard !fetched.tracks.isEmpty else { return old }
            let updated = makeScrobblePlaylist(serviceId: old.serviceId, remoteId: old.remoteId, fetched: fetched)
            try storeScrobblePlaylist(updated)
            return updated
        } catch {
            if refresh { throw error }
            return old
        }
    }

    public func removeScrobblePlaylist(id: String) async throws {
        try db.execute("DELETE FROM scrobble_playlists WHERE id=?1", [id])
        changes.publish(.scrobblePlaylists)
    }

    public func saveScrobblePlaylistLocally(id: String) async throws -> Playlist {
        guard let p = storedScrobblePlaylist(id) else { throw YTPError.notFound("not found") }
        return try await create(name: p.name, tracks: p.tracks)
    }

    private func makeScrobblePlaylist(serviceId: String, remoteId: String, fetched: ScrobbleFetchedPlaylist) -> ScrobblePlaylist {
        let trackList: [Track] = fetched.tracks.map { ref in
            let sid = Matching.songId(artist: ref.artist, title: ref.title)
            let existing = tracks.track(sid)
            return Track(videoId: sid, title: ref.title, artist: ref.artist, album: ref.album ?? existing?.album,
                         duration: ref.duration ?? existing?.duration, thumbnail: existing?.thumbnail)
        }
        let thumb = fetched.thumbnail ?? trackList.compactMap(\.thumbnail).first
        return ScrobblePlaylist(id: "\(serviceId):\(remoteId)", serviceId: serviceId, remoteId: remoteId,
                                name: fetched.title, creator: fetched.creator, thumbnail: thumb,
                                tracks: trackList, syncedAt: clock.unixNow())
    }

    private func storedScrobblePlaylist(_ id: String) -> ScrobblePlaylist? {
        guard let r = try? db.queryOne("SELECT data FROM scrobble_playlists WHERE id=?1", [id]), let j = r[0].text else { return nil }
        return try? JSONDecoder().decode(ScrobblePlaylist.self, from: Data(j.utf8))
    }

    private func storeScrobblePlaylist(_ p: ScrobblePlaylist) throws {
        tracks.upsert(p.tracks)
        let json = String(decoding: try JSONEncoder().encode(p), as: UTF8.self)
        try db.execute("""
            INSERT INTO scrobble_playlists(id, service, remote_id, name, creator, thumbnail, count, data, synced_at, added_at)
            VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?9)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name, creator=excluded.creator, thumbnail=excluded.thumbnail,
              count=excluded.count, data=excluded.data, synced_at=excluded.synced_at
            """, [p.id, p.serviceId, p.remoteId, p.name, p.creator, p.thumbnail, p.tracks.count, json, p.syncedAt])
        changes.publish(.scrobblePlaylists)
    }
}
